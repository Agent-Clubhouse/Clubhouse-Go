import Foundation
import Testing
@testable import CompanionDomain

@MainActor private final class AttentionService: CompanionService {
    var retried: [String] = []
    var responses: [CompanionTarget] = []
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws { responses.append(target) }
    func reconnect(hostID: String) async { retried.append(hostID) }
}

@Suite @MainActor struct CompanionAttentionAvailabilityTests {
    private let now = Date()
    private func host(_ id: String, _ connection: CompanionConnection, status: CompanionAgentStatus = .approval) -> CompanionHost {
        .init(id: id, name: "Mac \(id)", endpoint: "", connection: connection,
              projects: [.init(id: "project", name: "Project", agents: [
                .init(id: .init(hostID: id, projectID: "project", agentID: "same-local-id"), name: "Agent \(id)", subtitle: "", status: status, capabilities: [.approve])
              ])], hasLoadedCatalog: true)
    }
    private func approval(_ id: String) -> CompanionApproval {
        .init(id: id, toolName: "Edit", summary: "Edit a file",
              options: [.init(id: "allow", label: "Allow once", kind: .allowOnce)])
    }
    private func store(_ hosts: [CompanionHost], service: AttentionService = AttentionService()) -> CompanionStore {
        let store = CompanionStore(service: service)
        store.apply(.hosts(hosts))
        for host in hosts {
            for agent in host.allAgents {
                store.apply(.timeline(agent.id, items: [.approval(approval(host.id))], sequence: 1, reset: true))
            }
        }
        return store
    }

    @Test(arguments: [CompanionConnection.offline, .failed("Socket closed"), .connecting, .reconnecting, .synchronizing])
    func unavailableDesktopIsUnknownAndItsCachedApprovalCannotBeActedOn(connection: CompanionConnection) async throws {
        let service = AttentionService()
        let hosts = [host("a", .connected), host("b", connection)]
        let store = store(hosts, service: service)
        let availability = CompanionAttentionAvailability(hosts: hosts)
        let notice = try #require(availability.unavailableHosts.first)
        #expect(availability.unavailableHosts.map(\.id) == ["b"])
        #expect(notice.title == connection.sentence(hostName: "Mac b"))
        #expect(CompanionAttentionAvailability.UnavailableHost.detail.contains("unknown"))
        #expect(notice.isConnecting == [.connecting, .reconnecting, .synchronizing].contains(connection))
        #expect(notice.retryHostID == (notice.isConnecting ? nil : "b"))
        #expect(store.attentionItems(now: now).map(\.agent.id.hostID) == ["a"])
        #expect(store.needsYouCount == 1)
        let target = hosts[1].allAgents[0].id
        #expect(store.conversation(for: target).items.count == 1, "Cached history is retained, but not offered as an action")
        let cachedApproval = approval("b")
        await store.respond(cachedApproval, option: cachedApproval.options[0], target: target)
        #expect(service.responses.isEmpty)
        #expect(availability.emptyTitle == "No requests to show")
        #expect(availability.emptyDetail.contains("unavailable"))
    }

    @Test func bothOnlineKeepOneFlatOrderAndRestoreItemsAfterReconnect() {
        var hosts = [host("a", .connected), host("b", .offline)]
        hosts[0].projects[0].agents[0].detail = .init(state: "needs_permission", since: now.addingTimeInterval(-10))
        hosts[1].projects[0].agents[0].detail = .init(state: "needs_permission", since: now.addingTimeInterval(-60))
        let store = store(hosts)
        #expect(store.needsYouCount == 1)
        hosts[1].connection = .connected
        store.apply(.hosts(hosts))
        #expect(store.attentionItems(now: now).map(\.agent.id.hostID) == ["b", "a"], "Oldest first across desktop boundaries")
        #expect(store.needsYouCount == 2)
        #expect(CompanionAttentionAvailability(hosts: hosts).unavailableHosts.isEmpty)
    }

    @Test func neitherOnlineOffersSeparateScopedRetriesAndNoStaleRequests() async throws {
        let hosts = [host("a", .offline), host("b", .failed("Lost connection"))]
        let service = AttentionService()
        let store = store(hosts, service: service)
        let availability = CompanionAttentionAvailability(hosts: hosts)
        #expect(store.attentionItems(now: now).isEmpty && store.needsYouCount == 0)
        #expect(availability.unavailableHosts.map(\.id) == ["a", "b"])
        #expect(availability.emptyTitle != "All caught up")
        let retryHostID = try #require(availability.unavailableHosts[1].retryHostID)
        await store.reconnect(hostID: retryHostID)
        #expect(service.retried == ["b"], "Retry must target its own desktop, not every desktop or the selected chat")
    }

    @Test func reachableApprovalStillRoutesToItsDesktopWhenTheOtherIsOffline() async throws {
        let service = AttentionService()
        let store = store([host("a", .offline), host("b", .connected)], service: service)
        let item = try #require(store.attentionItems(now: now).first)
        guard case .approval(let approval) = item.kind else { Issue.record("Expected approval"); return }
        await store.respond(approval, option: approval.options[0], target: item.agent.id)
        #expect(service.responses == [item.agent.id])
        #expect(service.responses.first?.hostID == "b")
    }

    @Test func emptyCopyDistinguishesKnownEmptyUnknownCatalogAndNoPairing() {
        let hosts = [host("a", .connected, status: .idle), host("b", .connected, status: .idle)]
        #expect(store(hosts).attentionItems(now: now).isEmpty)
        let ready = CompanionAttentionAvailability(hosts: hosts)
        #expect(ready.emptyTitle == "All caught up" && ready.emptyDetail == "Nothing is waiting on you.")
        #expect(ready.emptySystemImage == "checkmark.circle")
        var incomplete = hosts
        incomplete[1].hasLoadedCatalog = false
        let unknown = CompanionAttentionAvailability(hosts: incomplete)
        #expect(unknown.emptyTitle == "No requests to show")
        #expect(unknown.emptyDetail.contains("still loading"))
        #expect(unknown.emptySystemImage == "arrow.triangle.2.circlepath")
        let unpaired = CompanionAttentionAvailability(hosts: [])
        #expect(unpaired.unavailableHosts.isEmpty)
        #expect(unpaired.emptyTitle == "No computers paired")
        #expect(unpaired.emptyDetail == "Pair a computer to see what needs you.")
        #expect(unpaired.emptySystemImage == "desktopcomputer")
    }

    @Test func quietReachableDesktopDoesNotHideUnknownPendingItemsOnTheOtherDesktop() {
        let hosts = [host("a", .connected, status: .idle), host("b", .offline)]
        let store = store(hosts)
        #expect(store.attentionItems(now: now).isEmpty && store.needsYouCount == 0)
        let availability = CompanionAttentionAvailability(hosts: hosts)
        #expect(availability.unavailableHosts.map(\.id) == ["b"])
        #expect(availability.emptyTitle == "No requests to show")
        #expect(availability.emptyDetail.contains("may be missing"))
        #expect(availability.emptySystemImage == "wifi.slash")
    }

    @Test func coldStartTier1ShowsQuietUpdatingSummaryUntilCatalogCompletes() {
        var tier1Empty = host("a", .connected, status: .idle)
        tier1Empty.hasLoadedCatalog = false
        tier1Empty.freshensQuietly = true
        #expect(tier1Empty.showsCurrentWork && !tier1Empty.isFreshening)
        let emptyAvailability = CompanionAttentionAvailability(hosts: [tier1Empty])
        #expect(emptyAvailability.connectionSummary == CompanionHomeSummary.fresheningLabel)
        #expect(CompanionAttentionAvailability.connectionSummary(in: [tier1Empty]) == "Updating…")
        #expect(emptyAvailability.emptyTitle == "No requests to show")
        #expect(!CompanionConnectionNotice(hosts: [tier1Empty]).isVisible)
        #expect(CompanionAttentionAvailability.subtitleText(requestCount: 0, connectionSummary: emptyAvailability.connectionSummary) == "0 requests · Updating…")
        #expect(CompanionAttentionAvailability.subtitleText(requestCount: 0, connectionSummary: emptyAvailability.connectionSummary, isAccessibilitySize: true) == "0 requests")

        var tier1NonEmpty = host("a", .connected, status: .approval)
        tier1NonEmpty.hasLoadedCatalog = false
        tier1NonEmpty.freshensQuietly = true
        let activeStore = store([tier1NonEmpty])
        #expect(activeStore.attentionItems(now: now).count == 1)
        let nonEmptySummary = CompanionAttentionAvailability.connectionSummary(in: [tier1NonEmpty])
        #expect(nonEmptySummary == "Updating…")
        #expect(!CompanionConnectionNotice(hosts: [tier1NonEmpty]).isVisible)
        #expect(CompanionAttentionAvailability.subtitleText(requestCount: 1, connectionSummary: nonEmptySummary) == "1 request · Updating…")
        #expect(CompanionAttentionAvailability.subtitleText(requestCount: 1, connectionSummary: nonEmptySummary, isAccessibilitySize: true) == "1 request")

        tier1NonEmpty.hasLoadedCatalog = true
        #expect(CompanionAttentionAvailability(hosts: [tier1NonEmpty]).connectionSummary == nil)
        #expect(CompanionAttentionAvailability.subtitleText(requestCount: 1, connectionSummary: nil) == "1 request")
    }

    @Test func connectionSummaryCoversFresheningMultiHostUnavailableAndEmpty() {
        #expect(CompanionAttentionAvailability(hosts: []).connectionSummary == nil)

        for connection in [CompanionConnection.connecting, .reconnecting, .synchronizing] {
            var warm = host("a", connection, status: .approval)
            warm.freshensQuietly = true
            warm.hasLoadedCatalog = true
            #expect(warm.isFreshening)
            #expect(CompanionAttentionAvailability(hosts: [warm]).connectionSummary == "Updating…")
        }

        let complete = host("a", .connected, status: .idle)
        var awaitingTier2 = host("b", .connected, status: .idle)
        awaitingTier2.hasLoadedCatalog = false
        #expect(CompanionAttentionAvailability(hosts: [complete, awaitingTier2]).connectionSummary == "Updating…")
        awaitingTier2.hasLoadedCatalog = true
        #expect(CompanionAttentionAvailability(hosts: [complete, awaitingTier2]).connectionSummary == nil)

        var partialOnline = host("a", .connected, status: .approval)
        partialOnline.hasLoadedCatalog = false
        let offline = host("b", .offline, status: .idle)
        #expect(CompanionAttentionAvailability(hosts: [partialOnline, offline]).connectionSummary == "Mac b offline")

        let connecting = host("b", .connecting, status: .idle)
        #expect(CompanionAttentionAvailability(hosts: [complete, connecting]).connectionSummary == "Mac b connecting")

        let secondOffline = host("c", .failed("Lost connection"), status: .idle)
        #expect(CompanionAttentionAvailability(hosts: [partialOnline, offline, secondOffline]).connectionSummary == "2 computers not connected")
    }
}
