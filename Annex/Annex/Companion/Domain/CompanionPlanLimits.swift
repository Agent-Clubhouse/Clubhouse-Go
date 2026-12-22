import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif
import Observation

/// Identity is always desktop-local. Never combine provider readings across accounts or machines.
struct CompanionPlanLimitsGroup: Identifiable, Sendable {
    let host: CompanionHost
    var id: String { host.id }
    var canRead: Bool { host.connection.canOperate && host.helperRouting?.version == 1 && host.helperRouting?.quota == true }
    var unavailableText: String? { unavailableText(now: Date()) }
    func unavailableText(now: Date) -> String? {
        if !host.connection.canOperate { return host.connectionSentence(now: now) }
        if !canRead { return "This computer doesn’t report plan limits." }
        return nil
    }
    /// A person can ask an unreachable computer to try again. One already recovering needs no second request.
    var canRetryConnection: Bool { !host.connection.canOperate && !host.connection.isRecovering }
    static func groups(_ hosts: [CompanionHost]) -> [Self] { hosts.map { Self(host: $0) } }
    func providerIDs(in page: CompanionHelperRouting) -> [String] {
        Set(host.providers.map(\.id)).union(page.providers.keys).sorted()
    }
}

/// A conversation never guesses a provider or reads another desktop's account.
struct CompanionAgentPlanLimitsScope: Equatable, Sendable {
    let hostID: String
    let providerID: String?

    init(target: CompanionTarget, agent: CompanionAgent?) {
        hostID = target.hostID
        providerID = agent?.orchestrator.flatMap { $0.isEmpty ? nil : $0 }
    }

    func group(in hosts: [CompanionHost]) -> CompanionPlanLimitsGroup? {
        hosts.first { $0.id == hostID }.map { CompanionPlanLimitsGroup(host: $0) }
    }

    func readableHosts(in hosts: [CompanionHost]) -> [CompanionHost] {
        guard providerID != nil, let group = group(in: hosts), group.canRead else { return [] }
        return [group.host]
    }
}

/// Screen-owned snapshots; no retained task, timer, service or callback. SwiftUI owns polling lifetime.
@MainActor @Observable final class CompanionPlanLimitsScreen {
    private(set) var readings: [String: CompanionHelperPresetsScreen] = [:]
    nonisolated deinit {}

    func load(hostID: String, read: @MainActor @Sendable (String) async throws -> CompanionHelperRouting) async {
        let reading: CompanionHelperPresetsScreen
        if let existing = readings[hostID] { reading = existing }
        else { reading = CompanionHelperPresetsScreen(); readings[hostID] = reading }
        await reading.load {
            let page = try await read(hostID)
            try Task.checkCancellation()
            return page
        }
    }
    func refresh(hosts: [CompanionHost], read: @escaping @MainActor @Sendable (String) async throws -> CompanionHelperRouting) async {
        await withTaskGroup(of: Void.self) { group in
            let ids = CompanionPlanLimitsGroup.groups(hosts).filter(\.canRead).map(\.id)
            for id in ids {
                group.addTask { await self.load(hostID: id, read: read) }
            }
        }
    }
    func poll(hostID: String, read: @escaping @MainActor @Sendable (String) async throws -> CompanionHelperRouting) async {
        repeat {
            guard !Task.isCancelled else { return }
            await load(hostID: hostID, read: read)
            guard !Task.isCancelled, let delay = readings[hostID]?.settings?.nextRefreshDelay else { return }
            do { try await AnnexClock.live.sleep(.seconds(delay)) } catch { return }
        } while !Task.isCancelled
    }
}
