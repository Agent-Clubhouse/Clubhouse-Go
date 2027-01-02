import Foundation
import Observation

/// Narrow per-host metadata slice observed by an open chat, composer, footer, and content previews.
/// Excludes per-agent status/activity/subtitle churn so bystander ticks never invalidate open chats.
nonisolated struct CompanionHostMetadata: Equatable, Sendable {
    var id: String
    var name: String
    var connection: CompanionConnection
    var lastSeen: Date?
    var controlEpoch: String?
    var hasLoadedCatalog: Bool
    var theme: CompanionDesktopTheme?
    var richContentAvailable: Bool?
    var canControl: Bool
    var contentPermissionScope: String?
    var attachments: CompanionAttachmentLimits?
    var terminal: CompanionTerminalSupport?
    var dispatcherProjectID: String?
    var dispatcherAgentID: CompanionTarget?
    var dispatcherEnabled: Bool
    var dispatcherIsLoading: Bool
    var dispatcherDisplayName: String

    init(_ host: CompanionHost) {
        id = host.id
        name = host.name
        connection = host.connection
        lastSeen = host.lastSeen
        controlEpoch = host.controlEpoch
        hasLoadedCatalog = host.hasLoadedCatalog
        theme = host.theme
        richContentAvailable = host.richContentAvailable
        canControl = host.canControl
        contentPermissionScope = host.contentPermissionScope
        attachments = host.attachments
        terminal = host.terminal
        dispatcherProjectID = host.dispatcher?.projectID
        dispatcherAgentID = host.dispatcher?.agent?.id
        dispatcherEnabled = host.dispatcher?.enabled == true
        dispatcherIsLoading = host.dispatcher?.isLoading == true
        dispatcherDisplayName = host.dispatcherDisplayName
    }

    func isDispatcher(_ target: CompanionTarget) -> Bool {
        target.hostID == id && dispatcherProjectID == target.projectID
    }
}

/// Minimal per-host theme summary so root theme calculation ignores bystander agent churn.
nonisolated struct CompanionHostThemeEntry: Equatable, Sendable {
    var id: String
    var isConnected: Bool
    var theme: CompanionDesktopTheme?

    init(_ host: CompanionHost) {
        id = host.id
        isConnected = host.connection == .connected
        theme = host.theme
    }
}

/// Minimal waiting-agent projection for `otherAgentBanner` in an open chat.
/// Only includes agents whose `status.needsYou` is true, so idle/working churn never invalidates it.
nonisolated struct CompanionNeedsYouBannerAgent: Identifiable, Equatable, Sendable {
    var id: CompanionTarget
    var name: String
    var status: CompanionAgentStatus
}

/// Lightweight identity-only fingerprint for `CompanionSenderResolver`.
/// Excludes status, subtitle, activity, and capabilities so bystander status ticks skip rebuilding
/// the 84-agent sender dictionaries altogether.
struct CompanionSenderDirectoryFingerprint: Equatable, Sendable {
    struct RemoteHost: Equatable, Sendable {
        var hostID: String
        var hostName: String
        var agents: [CompanionSenderIdentity]
    }

    var hostID: String
    var localAgents: [CompanionSenderIdentity]
    var remoteHosts: [RemoteHost]

    init(host: CompanionHost, hosts: [CompanionHost]) {
        let ownID = host.id.lowercased()
        hostID = ownID
        localAgents = Self.identities(host)
        remoteHosts = hosts.compactMap { other in
            let id = other.id.lowercased()
            guard id != ownID else { return nil }
            return RemoteHost(hostID: id, hostName: other.name, agents: Self.identities(other))
        }
    }

    // Project straight to the visible fields without copying every full agent into a temporary list.
    private static func identities(_ host: CompanionHost) -> [CompanionSenderIdentity] {
        var result: [CompanionSenderIdentity] = []
        result.reserveCapacity(host.projects.reduce(1) { $0 + $1.agents.count })
        for project in host.projects {
            for agent in project.agents { result.append(.init(agent: agent)) }
        }
        if let dispatcher = host.dispatcherAgent { result.append(.init(agent: dispatcher)) }
        return result
    }
}

/// Per-host observable slice lazily created by `CompanionStore` for open views.
/// Separates host metadata, project names, Dispatcher settings, and static sender identities from `store.hosts`.
@MainActor @Observable final class CompanionHostState {
    // Value snapshots only; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}

    private(set) var metadata: CompanionHostMetadata?
    private(set) var projectNames: [String: String]
    /// Separate observable flag so toggling a Dispatcher voice call never invalidates non-Dispatcher chats.
    private(set) var dispatcherVoiceCallActive: Bool
    /// Stored behind `@ObservationIgnored` and published via `withMutation(keyPath:)` so canonically equal
    /// but UTF-8 byte-different edits (e.g. NFC `"é"` -> NFD `"e\u{301}"`) still notify observers instead
    /// of being suppressed by `@Observable`'s synthesized `Equatable` check.
    @ObservationIgnored private var storedDispatcherSettings: CompanionDispatcherSettings?
    var dispatcherSettings: CompanionDispatcherSettings? {
        access(keyPath: \.dispatcherSettings)
        return storedDispatcherSettings
    }
    private(set) var senderResolver: CompanionSenderResolver
    @ObservationIgnored private var senderDirectoryFingerprint: CompanionSenderDirectoryFingerprint?

    init(host: CompanionHost?, allHosts: [CompanionHost], catalog: CompanionProjectCatalog) {
        metadata = host.map(CompanionHostMetadata.init)
        projectNames = Self.makeProjectNames(host, catalog: catalog)
        dispatcherVoiceCallActive = host?.dispatcher?.voiceCallActive == true
        storedDispatcherSettings = host?.dispatcherSettings
        let directory = host.map { CompanionSenderDirectoryFingerprint(host: $0, hosts: allHosts) }
        senderDirectoryFingerprint = directory
        senderResolver = CompanionSenderResolver(directory: directory)
    }

    func update(host: CompanionHost?, allHosts: [CompanionHost], catalog: CompanionProjectCatalog) {
        let nextMetadata = host.map(CompanionHostMetadata.init)
        if metadata != nextMetadata { metadata = nextMetadata }
        let nextProjectNames = Self.makeProjectNames(host, catalog: catalog)
        if projectNames != nextProjectNames { projectNames = nextProjectNames }
        let nextVoiceCallActive = host?.dispatcher?.voiceCallActive == true
        if dispatcherVoiceCallActive != nextVoiceCallActive { dispatcherVoiceCallActive = nextVoiceCallActive }
        let nextSettings = host?.dispatcherSettings
        if !Self.exactSettingsEqual(storedDispatcherSettings, nextSettings) {
            withMutation(keyPath: \.dispatcherSettings) {
                storedDispatcherSettings = nextSettings
            }
        }
        let nextFingerprint = host.map { CompanionSenderDirectoryFingerprint(host: $0, hosts: allHosts) }
        if senderDirectoryFingerprint != nextFingerprint {
            senderDirectoryFingerprint = nextFingerprint
            let nextResolver = CompanionSenderResolver(directory: nextFingerprint)
            if senderResolver != nextResolver { senderResolver = nextResolver }
        }
    }

    static func exactSettingsEqual(_ lhs: CompanionDispatcherSettings?, _ rhs: CompanionDispatcherSettings?) -> Bool {
        guard lhs == rhs else { return false }
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return lhs.agentID.utf8.elementsEqual(rhs.agentID.utf8)
            && lhs.identity.name.utf8.elementsEqual(rhs.identity.name.utf8)
            && exactOptionalStringEqual(lhs.identity.emoji, rhs.identity.emoji)
            && exactOptionalStringEqual(lhs.personality?.text, rhs.personality?.text)
    }

    private static func exactOptionalStringEqual(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case (let a?, let b?): a.utf8.elementsEqual(b.utf8)
        default: false
        }
    }

    private static func makeProjectNames(_ host: CompanionHost?, catalog: CompanionProjectCatalog) -> [String: String] {
        guard let host else { return [:] }
        return Dictionary(host.projects.map { project in
            let name = catalog.entry(containing: .init(hostID: host.id, projectID: project.id))?.project.name ?? project.name
            return (project.id, name)
        }, uniquingKeysWith: { first, _ in first })
    }
}

/// Per-agent observable slice lazily created by `CompanionStore` for open chats and controls.
/// Updates only when this target's own `CompanionAgent` or expiry-filtered grant requests change.
@MainActor @Observable final class CompanionAgentState {
    // Value snapshots only; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}

    private(set) var agent: CompanionAgent?
    private(set) var grantRequests: [CompanionGrantRequest]
    /// Unfiltered operable grant requests for this agent so explicit-date queries (`grantRequests(for:now:)`)
    /// stay accurate while observation tracks the expiry-filtered `grantRequests` projection.
    @ObservationIgnored private(set) var allGrantRequests: [CompanionGrantRequest]
    /// What this agent presents, while its computer offers presentations and can be controlled now.
    private(set) var artifactPresentation: CompanionArtifactPresentation?

    init(target: CompanionTarget, host: CompanionHost?, now: Date) {
        let currentAgent = host?.agent(for: target)
        agent = currentAgent
        let raw = Self.makeRawGrantRequests(target: target, host: host, agentPresent: currentAgent != nil)
        allGrantRequests = raw
        grantRequests = raw.filter { !$0.isExpired(at: now) }
        artifactPresentation = Self.makeArtifactPresentation(target: target, host: host, agentPresent: currentAgent != nil)
    }

    func update(target: CompanionTarget, host: CompanionHost?, now: Date) {
        let nextAgent = host?.agent(for: target)
        if agent != nextAgent { agent = nextAgent }
        refreshGrantRequests(target: target, host: host, now: now)
        let nextPresentation = Self.makeArtifactPresentation(target: target, host: host, agentPresent: nextAgent != nil)
        if artifactPresentation != nextPresentation { artifactPresentation = nextPresentation }
    }

    func refreshGrantRequests(target: CompanionTarget, host: CompanionHost?, now: Date) {
        let raw = Self.makeRawGrantRequests(target: target, host: host, agentPresent: agent != nil)
        allGrantRequests = raw
        let nextGrants = raw.filter { !$0.isExpired(at: now) }
        if grantRequests != nextGrants { grantRequests = nextGrants }
    }

    private static func makeArtifactPresentation(target: CompanionTarget, host: CompanionHost?, agentPresent: Bool) -> CompanionArtifactPresentation? {
        guard let host, host.artifactPresentationsSupported, host.connection.canOperate, host.canControl, agentPresent else { return nil }
        return host.artifactPresentations.last { $0.presenter == target }
    }

    private static func makeRawGrantRequests(target: CompanionTarget, host: CompanionHost?, agentPresent: Bool) -> [CompanionGrantRequest] {
        guard let host, host.connection.canOperate, host.canControl, agentPresent else { return [] }
        return host.grantRequests.filter { $0.agentTarget == target }
    }
}
