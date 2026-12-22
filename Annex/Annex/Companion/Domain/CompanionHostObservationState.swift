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
    var canStatFiles: Bool
    var contentPermissionScope: String?
    var attachments: CompanionAttachmentLimits?
    var canAnswerPersistentApprovals: Bool
    var canEditSettings: Bool
    var canEditDispatcherSettings: Bool
    var canStopAgents: Bool
    var canSetContextWindow: Bool
    var canUpdateApp: Bool
    var canAnswerGrantRequests: Bool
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
        canStatFiles = host.canStatFiles
        contentPermissionScope = host.contentPermissionScope
        attachments = host.attachments
        canAnswerPersistentApprovals = host.canAnswerPersistentApprovals
        canEditSettings = host.canEditSettings
        canEditDispatcherSettings = host.canEditDispatcherSettings
        canStopAgents = host.canStopAgents
        canSetContextWindow = host.canSetContextWindow
        canUpdateApp = host.canUpdateApp
        canAnswerGrantRequests = host.canAnswerGrantRequests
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
private nonisolated struct CompanionSenderDirectoryFingerprint: Equatable, Sendable {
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
        localAgents = host.allAgents.map(CompanionSenderIdentity.init(agent:))
        var remotes: [RemoteHost] = []
        for other in hosts where other.id.lowercased() != ownID {
            remotes.append(RemoteHost(
                hostID: other.id.lowercased(),
                hostName: other.name,
                agents: other.allAgents.map(CompanionSenderIdentity.init(agent:))
            ))
        }
        remoteHosts = remotes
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
        senderDirectoryFingerprint = host.map { CompanionSenderDirectoryFingerprint(host: $0, hosts: allHosts) }
        senderResolver = CompanionSenderResolver(host: host, hosts: allHosts)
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
            let nextResolver = CompanionSenderResolver(host: host, hosts: allHosts)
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

    init(target: CompanionTarget, host: CompanionHost?, now: Date) {
        let currentAgent = host?.agent(for: target)
        agent = currentAgent
        let raw = Self.makeRawGrantRequests(target: target, host: host, agentPresent: currentAgent != nil)
        allGrantRequests = raw
        grantRequests = raw.filter { !$0.isExpired(at: now) }
    }

    func update(target: CompanionTarget, host: CompanionHost?, now: Date) {
        let nextAgent = host?.agent(for: target)
        if agent != nextAgent { agent = nextAgent }
        refreshGrantRequests(target: target, host: host, now: now)
    }

    func refreshGrantRequests(target: CompanionTarget, host: CompanionHost?, now: Date) {
        let raw = Self.makeRawGrantRequests(target: target, host: host, agentPresent: agent != nil)
        allGrantRequests = raw
        let nextGrants = raw.filter { !$0.isExpired(at: now) }
        if grantRequests != nextGrants { grantRequests = nextGrants }
    }

    private static func makeRawGrantRequests(target: CompanionTarget, host: CompanionHost?, agentPresent: Bool) -> [CompanionGrantRequest] {
        guard let host, host.connection.canOperate, host.canAnswerGrantRequests, agentPresent else { return [] }
        return host.grantRequests.filter { $0.agentTarget == target && (!$0.isAppUpdate || host.canUpdateApp) }
    }
}
