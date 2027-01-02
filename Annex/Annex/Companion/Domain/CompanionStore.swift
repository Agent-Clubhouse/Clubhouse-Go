import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif
import Observation

@MainActor @Observable final class CompanionStore {
    // Concrete service/persistence ownership is reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    var hosts: [CompanionHost] = [] {
        didSet {
            rawHosts = hosts
            let present = !hosts.isEmpty
            if hasHosts != present { hasHosts = present }
            reconcileFileStatHosts(previous: oldValue); rebuildProjectCatalog()
            synchronizeHostObservationStates()
            let catalog = CompanionShareCatalog(hosts: hosts)
            if catalog != shareCatalog { shareCatalog = catalog }
        }
    }
    private(set) var shareCatalog: CompanionShareCatalog = .init()
    /// Non-observable mirror of `hosts` so lazy per-host/per-agent slices seed without subscribing to `hosts`.
    @ObservationIgnored private var rawHosts: [CompanionHost] = []
    @ObservationIgnored private var hostStates: [String: CompanionHostState] = [:]
    @ObservationIgnored private var agentStates: [CompanionTarget: CompanionAgentState] = [:]
    /// Narrow presence flag so root overlays do not re-evaluate on every agent status or catalog update (#1204).
    private(set) var hasHosts: Bool = false
    /// Narrow host ID list, theme summaries, helper labels, badge count, and waiting agents for root/chat chrome.
    private(set) var hostIDs: [String] = []
    private(set) var hostThemes: [CompanionHostThemeEntry] = []
    private(set) var helperRoutingLabelsByHost: [String: CompanionHelperRouting.Labels] = [:]
    private(set) var needsYouBannerAgents: [CompanionNeedsYouBannerAgent] = []
    private(set) var needsYouBadgeCount: Int = 0
    private(set) var dispatcherNeedsYouBadgeCount: Int = 0

    func hostState(forHostID hostID: String) -> CompanionHostState {
        if let state = hostStates[hostID] { return state }
        let host = rawHosts.first { $0.id == hostID }
        let state = CompanionHostState(host: host, allHosts: rawHosts, catalog: cachedProjectCatalog)
        hostStates[hostID] = state
        return state
    }

    func agentState(for target: CompanionTarget) -> CompanionAgentState {
        if let state = agentStates[target] { return state }
        let host = rawHosts.first { $0.id == target.hostID }
        let state = CompanionAgentState(target: target, host: host, now: clock.now())
        agentStates[target] = state
        return state
    }

    func hostMetadata(forHostID hostID: String) -> CompanionHostMetadata? {
        hostState(forHostID: hostID).metadata
    }

    func hostMetadata(for target: CompanionTarget) -> CompanionHostMetadata? {
        hostState(forHostID: target.hostID).metadata
    }

    func senderResolver(for target: CompanionTarget) -> CompanionSenderResolver {
        hostState(forHostID: target.hostID).senderResolver
    }

    private func synchronizeHostObservationStates() {
        let hostsByID = Dictionary(rawHosts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (hostID, state) in hostStates {
            state.update(host: hostsByID[hostID], allHosts: rawHosts, catalog: cachedProjectCatalog)
        }
        let now = clock.now()
        for (target, state) in agentStates {
            state.update(target: target, host: hostsByID[target.hostID], now: now)
        }
        let nextHostIDs = rawHosts.map(\.id)
        if hostIDs != nextHostIDs { hostIDs = nextHostIDs }
        let nextThemes = rawHosts.map(CompanionHostThemeEntry.init)
        if hostThemes != nextThemes { hostThemes = nextThemes }
        let nextLabels = Dictionary(rawHosts.map { ($0.id, $0.helperRoutingLabels) }, uniquingKeysWith: { first, _ in first })
        if helperRoutingLabelsByHost != nextLabels { helperRoutingLabelsByHost = nextLabels }
        var nextBanner: [CompanionNeedsYouBannerAgent] = []
        for host in rawHosts {
            for agent in host.allAgents where agent.status.needsYou {
                nextBanner.append(.init(id: agent.id, name: agent.name, status: agent.status))
            }
        }
        if needsYouBannerAgents != nextBanner { needsYouBannerAgents = nextBanner }
        refreshTimeDependentHostBadges()
    }

    /// Recomputes time-dependent Needs-you and Dispatcher badge counts (which filter out expired
    /// helper and grant requests) and publishes only when a count actually changes.
    private func refreshTimeDependentHostBadges() {
        let now = clock.now()
        var nextBadge = 0
        var nextDispatcherBadge = 0
        for host in rawHosts where host.showsCurrentWork {
            for agent in host.allAgents where agent.status.needsYou {
                nextBadge += 1
            }
            let helpers = helperRequests(on: host, now: now)
            let grants = grantRequests(on: host, now: now)
            // A file offer's outcome is news, not something to answer.
            nextBadge += helpers.count + grants.count { $0.fileOfferOutcome == nil } + host.dispatcherHelperPermissions.count
            let dispatcherTarget = host.dispatcher?.liveAgent?.id
            nextDispatcherBadge += (host.dispatcher?.liveAgent?.status.needsYou == true ? 1 : 0)
                + helpers.filter { $0.agentTarget == dispatcherTarget }.count
                + grants.filter { $0.agentTarget == dispatcherTarget }.count
        }
        if needsYouBadgeCount != nextBadge { needsYouBadgeCount = nextBadge }
        if dispatcherNeedsYouBadgeCount != nextDispatcherBadge { dispatcherNeedsYouBadgeCount = nextDispatcherBadge }
    }
    /// Initial empty storage is unknown; an actual empty report is authoritative.
    private(set) var hasReceivedHostReport = false
    @ObservationIgnored private(set) var cachedProjectCatalog: CompanionProjectCatalog = .init()
    private(set) var projectCatalogRevision: UInt64 = 0
    private var projectLinksSourceID: String? {
        didSet {
            if oldValue != projectLinksSourceID {
                rebuildProjectCatalog()
                synchronizeHostObservationStates()
            }
        }
    }

    /// Build at snapshot mutation time, outside SwiftUI's deep List/context-menu accumulation.
    private func rebuildProjectCatalog() {
        cachedProjectCatalog = .init(hosts: rawHosts, links: projectLinks?.projectLinks ?? [])
        projectCatalogRevision &+= 1
    }
    var projectLinks: AnnexProjectLinks? {
        let capable = hosts.filter { $0.canControl && $0.projectLinks != nil }
        let connected = capable.filter { $0.connection.canOperate }
        let eligible = connected.isEmpty ? capable : connected
        return (eligible.first { $0.id == projectLinksSourceID } ?? eligible.first)?.projectLinks
    }
    /// The agent on screen. A conversation left stale by a resync reloads here, once its desktop can serve history.
    var selection: CompanionTarget? {
        didSet { if selection != oldValue { flushDrafts(); reloadSelectionIfStale() } }
    }
    var drafts: [CompanionTarget: String] = [:] {
        didSet { persistDraftChanges(from: oldValue) }
    }
    /// Images picked for each agent's next message. Kept for this session only, not across launches.
    var attachmentDrafts: [CompanionTarget: [CompanionImageAttachment]] = [:]
    @ObservationIgnored private(set) var conversations = CompanionConversations() {
        didSet {
            let written = conversations.soleWrite
            conversations.forgetWrites()
            let targets = written.map { [$0] }
                ?? Array(Set(conversations.keys).union(conversationStates.keys).union(fileStatContexts.keys))
            for target in targets {
                synchronizeConversationState(for: target)
                refreshFileStatContext(for: target)
            }
        }
    }
    @ObservationIgnored private var conversationStates: [CompanionTarget: CompanionConversationState] = [:]
    @ObservationIgnored private var narrowConversationUpdate: (target: CompanionTarget, update: CompanionConversationState.NarrowUpdate, previousMessage: (index: Int, message: CompanionMessage)?)?

    func conversationState(for target: CompanionTarget) -> CompanionConversationState {
        if let state = conversationStates[target] { return state }
        let state = CompanionConversationState(conversations[target])
        conversationStates[target] = state
        return state
    }

    func conversationChrome(for target: CompanionTarget) -> CompanionConversationChrome { conversationState(for: target).chrome }
    func conversationDecisions(for target: CompanionTarget) -> CompanionConversationDecisionState { conversationState(for: target).decisionState }
    /// Telemetry-only count that does not register an Observation dependency on tool/message inserts.
    func untrackedItemCount(for target: CompanionTarget) -> Int { conversations[target]?.items.count ?? 0 }

    private func synchronizeConversationState(for target: CompanionTarget) {
        CompanionStreamWork.record?(.conversationSync)
        let narrow = target == narrowConversationUpdate?.target ? narrowConversationUpdate : nil
        conversationStates[target]?.replace(with: conversations[target],
            update: narrow?.update, previousMessage: narrow?.previousMessage)
    }
    /// Home needs only decision values, not transcript text/sequence revisions. Update this
    /// projection at decision replacement/upsert/removal boundaries, never for stream chunks.
    private(set) var homeDecisionItems: [CompanionTarget: [CompanionTimelineItem]] = [:]
    private var pendingCommandOwners: [CompanionTarget: UUID] = [:]
    var pendingCommands: Set<CompanionTarget> { Set(pendingCommandOwners.keys) }

    /// All target barriers are leases. A retired call can never release a replacement's barrier.
    private func reserveCommand(_ target: CompanionTarget, owner: UUID = UUID()) -> UUID? {
        guard !isShutDown, pendingCommandOwners[target] == nil else { return nil }
        pendingCommandOwners[target] = owner
        return owner
    }
    private func ownsCommand(_ target: CompanionTarget, owner: UUID) -> Bool {
        !isShutDown && pendingCommandOwners[target] == owner
    }
    @discardableResult private func releaseCommand(_ target: CompanionTarget, owner: UUID) -> Bool {
        guard pendingCommandOwners[target] == owner else { return false }
        pendingCommandOwners[target] = nil
        return true
    }
    /// Catalogue cleanup can invalidate A and admit B for the same value target.
    /// Only the current reservation may release that target's pending membership.
    private struct SettingsMutationReservation {
        let target: CompanionTarget
        let id: UUID
    }
    private var settingsMutationOwners: [CompanionTarget: UUID] = [:]
    /// Keep mutations blocked until Sleep is confirmed or a retired confirmation is resolved by fresh catalog state.
    private(set) var sleepRequests: Set<CompanionTarget> = []
    private(set) var sleepRefreshes: Set<CompanionTarget> = []
    private var confirmedSleepCommands: [CompanionTarget: String] = [:]
    private var retiredSleepConfirmations: Set<CompanionTarget> = []
    private var providerV2Flows: [CompanionTarget: CompanionProviderV2Flow] = [:]
    private(set) var settingsRevisions: [CompanionTarget: UUID] = [:]
    /// Learned only from reads the user already requested; listing agents never fetches settings.
    private(set) var projectAccessDefaults: [CompanionProjectTarget: CompanionPermissionLevel] = [:]
    private(set) var agentAccessDefaults: [CompanionTarget: CompanionPermissionLevel] = [:]
    /// A reply cannot cross a disconnect, pairing replacement, desktop epoch or catalog replacement.
    @ObservationIgnored private var accessDefaultGenerations: [String: UUID] = [:]
    /// Every error and notice this store shows, one per place it belongs (#1131). One property serves every place that
    /// draws a notice, so a write that changes nothing (clearing a notice that isn't there, as most actions do on
    /// start) must not invalidate them all: only a real change notifies.
    var notices: CompanionNotices {
        get { access(keyPath: \.notices); return storedNotices }
        set {
            guard newValue != storedNotices else { return }
            withMutation(keyPath: \.notices) { storedNotices = newValue }
        }
    }
    @ObservationIgnored private var storedNotices = CompanionNotices()
    /// The `wrong_machine` refusal behind a chat's error, while it shows.
    private(set) var wrongMachines: [CompanionTarget: CompanionWrongMachine] = [:]
    /// Helper requests being answered, and why an answer failed, by `CompanionHelperRequest.slot`.
    private(set) var helperRequestsInFlight: Set<String> = []
    private var consumedHelperRequests = CompanionConsumedHelperRequests()
    /// Grant requests being answered, and why an answer didn't go through, by `CompanionGrantRequest.slot`.
    private(set) var grantRequestsInFlight: Set<String> = []
    /// Dispatcher helper permission answers being sent, by `CompanionDispatcherHelperPermission.slot`.
    private(set) var dispatcherHelperPermissionsInFlight: Set<String> = []
    /// Which mounted screen presents each shared alert: the one that claimed it last (#833). SwiftUI cannot present the
    /// same alert from two screens that are mounted at once.
    private(set) var noticeAlertOwners: [CompanionNotice.Key: CompanionNoticeOwners] = [:]
    @ObservationIgnored private var announcedDecisions: [CompanionTarget: Set<String>] = [:]

    /// The first of `ids` not yet announced in this conversation. Remembered across mounts, so returning
    /// to a tab does not repeat the announcement (#833).
    func takeDecisionAnnouncement(_ ids: [String], for target: CompanionTarget) -> String? {
        let added = ids.first { announcedDecisions[target]?.contains($0) != true }
        announcedDecisions[target, default: []].formUnion(ids)
        return added
    }
    /// An answer whose outcome is unknown, by slot. Sending the same answer again reuses its command id, so the desktop
    /// replays its receipt instead of answering twice.
    private var grantAnswerAttempts: [String: (answer: CompanionGrantRequest.Answer, mode: AnnexUpdateMode?, digest: String?, commandID: String)] = [:]
    private(set) var appUpdateInFlight: Set<String> = []
    private(set) var appUpdateChecksInFlight: Set<String> = []
    private var appUpdateCheckAttempts: [String: (epoch: String?, commandID: String)] = [:]
    private var appUpdateChecksAlreadyRunning: [String: UUID] = [:]
    private struct AppUpdateAttemptKey: Hashable {
        var hostID: String
        var epoch: String?
        var requestID: String?
    }
    private struct AppUpdateAttempt: Equatable {
        var commandID: String
        var previousRequestID: String?
        var requestID: String?
        var initialVersion: String?
        var targetVersion: String?
    }
    private var appUpdateAttempts: [AppUpdateAttemptKey: AppUpdateAttempt] = [:]
    private(set) var spawnInProgress = false
    private(set) var uncertainSpawnRequest: CompanionSpawnRequest?
    private(set) var createInProgress = false
    private(set) var uncertainCreateRequest: CompanionCreateRequest?
    /// The durable agent just created from this phone, so its chat can offer "Wake with a message".
    var justCreated: CompanionTarget?
    var justCreatedContext: CompanionCreatedContext?
    private struct PendingRemoteWorkflow { let commandID: String; let epoch: String }
    private var pendingRemoteWorkflows: [CompanionRemoteWorkflow: PendingRemoteWorkflow] = [:]
    private var remoteWorkflowOwners: [CompanionRemoteWorkflow: UUID] = [:]
    private struct PendingPolicyUpdate { let commandID: String; let epoch: String }
    private var pendingPolicyUpdates: [CompanionTarget: PendingPolicyUpdate] = [:]
    /// Pin and inactive changes sent to a desktop, shown until it confirms them.
    private(set) var pendingProjectStates: [CompanionProjectTarget: CompanionProjectState] = [:]
    private var pendingLinkedProjectStates: [String: CompanionProjectState] = [:]
    private var linkedProjectStateSources: [String: CompanionProjectTarget] = [:]
    /// Finished runs dismissed or cleared on a desktop, hidden until it confirms.
    private(set) var pendingFinishedRemovals: Set<CompanionTarget> = []
    /// Finished runs removed from here. The catalog may still list an exited agent for a minute; this keeps it from coming back.
    private var dismissedFinished: Set<CompanionTarget> = []
    private var fetchedReviews: [CompanionTarget: [String: CompanionFullReview]] = [:]
    var fullReviews: [CompanionTarget: [String: CompanionFullReview]] = [:]
    @ObservationIgnored private let service: any CompanionService
    @ObservationIgnored private var artifactObservers: [UUID: (CompanionAgentArtifactScope, AsyncStream<AnnexAgentArtifact.Change>.Continuation)] = [:]

    func agentArtifactScope(for target: CompanionTarget) -> CompanionAgentArtifactScope? {
        isShutDown ? nil : service.agentArtifactScope(for: target)
    }

    /// An optional feature the service adopts by conforming to its protocol. Nil when it doesn't, or after shutdown.
    func serviceFeature<Feature>(_ feature: Feature.Type) -> Feature? {
        isShutDown ? nil : service as? Feature
    }

    func agentArtifact(_ request: AnnexAgentArtifact.Request, scope: CompanionAgentArtifactScope) async throws -> AnnexAgentArtifact.Reply {
        try Task.checkCancellation()
        guard agentArtifactScope(for: scope.target) == scope else { throw AnnexTransportError.disconnected }
        let reply = try await service.agentArtifact(request, scope: scope)
        try Task.checkCancellation()
        guard agentArtifactScope(for: scope.target) == scope else { throw AnnexTransportError.disconnected }
        return reply
    }

    /// Multicast so a list and one or more panes can observe the same socket independently.
    func agentArtifactChanges(_ scope: CompanionAgentArtifactScope) -> AsyncStream<AnnexAgentArtifact.Change> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<AnnexAgentArtifact.Change>.makeStream()
        guard agentArtifactScope(for: scope.target) == scope else { continuation.finish(); return stream }
        artifactObservers[id] = (scope, continuation)
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.artifactObservers.removeValue(forKey: id) }
        }
        return stream
    }
    @ObservationIgnored private let draftPersistence: (any CompanionDraftPersistence)?
    @ObservationIgnored private var draftSaveTask: Task<Void, Never>?
    @ObservationIgnored private var draftsNeedSaving = false
    @ObservationIgnored private var draftEditTarget: CompanionTarget?
    @ObservationIgnored private var didRestoreDrafts = false
    @ObservationIgnored private var listeningTask: Task<Void, Never>?
    private var isShutDown = false
    @ObservationIgnored private var sendRequests: [String: CompanionSendRequest] = [:]
    var wakeMessageChoices: [CompanionTarget: CompanionWakeChoice] = [:]
    func firstMessageChoice(for target: CompanionTarget) -> CompanionWakeChoice {
        let choices = CompanionWakeChoice.firstMessageChoices(hasSession: agent(for: target)?.hasSession)
        return wakeMessageChoices[target].flatMap { choices.contains($0) ? $0 : nil } ?? choices[0]
    }
    private struct HistoryLoadOwner: Equatable {
        let id = UUID()
        /// Began while the host could serve history for this connection (connected, or synchronizing and readable).
        /// A later resync or connection loss retires it; a startup read that began before then keeps its owner.
        let beganWithOperableConnection: Bool
    }
    @ObservationIgnored private var historyGenerations: [CompanionTarget: HistoryLoadOwner] = [:]
    /// One computer's Needs you chats still to read, and how many loops are reading them.
    private nonisolated final class ChatQueue { var waiting: [CompanionTarget] = []; var loops = 0 }
    @ObservationIgnored private var chatQueues: [String: ChatQueue] = [:]
    /// Desktop ids of uploaded images, by `CompanionMessageImage.id`, so a retry doesn't upload them again.
    @ObservationIgnored private var uploadedAttachmentIDs: [String: String] = [:]
    /// Sessions that refused images (`images_not_supported`), by agent. A new session may take them.
    private var imagesRefused: [CompanionTarget: String] = [:]
    /// Each agent's current conversation content hints, from its latest chat snapshot. Archives own theirs.
    private var fileLinkRules: [CompanionTarget: CompanionFileLinkRules] = [:] {
        didSet {
            for target in Set(oldValue.keys).union(fileLinkRules.keys) where oldValue[target] != fileLinkRules[target] {
                refreshFileStatContext(for: target)
            }
        }
    }
    /// Stable metadata projection: streaming text never republishes the preview environment.
    private(set) var fileStatContexts: [CompanionTarget: CompanionFileStatContext] = [:]
    private var confirmedFileStats: [CompanionFileStatScope: Set<CompanionRawPath>] = [:]
    private var fileStatRevisions: [CompanionFileStatScope: UInt64] = [:]
    private var fileStatTrust: [String: UUID] = [:]
    private var fileStatPairingsInFlight: Set<String> = []
    @ObservationIgnored private var fileStatWork: [CompanionFileStatScope: CompanionFileStatWork] = [:]
    @ObservationIgnored private var fileStatClock: UInt64 = 0
    @ObservationIgnored let clock: AnnexClock
    @ObservationIgnored private var remoteImages: [String: CompanionImageBytes] = [:]
    @ObservationIgnored private var remoteImageOrder: [String] = []

    init(service: any CompanionService, draftPersistence: (any CompanionDraftPersistence)? = nil, clock: AnnexClock = .live) {
        self.service = service
        self.clock = clock
        self.draftPersistence = draftPersistence
        self.drafts = draftPersistence?.load() ?? [:]
        self.didRestoreDrafts = true
    }

    func start() {
        guard !isShutDown, listeningTask == nil else { return }
        let events = service.events()
        listeningTask = Task { [weak self] in
            for await event in events {
                guard !Task.isCancelled else { break }
                self?.apply(event)
            }
        }
    }

    /// Native edits identify their target, avoiding a scan of unrelated long drafts.
    func setDraft(_ text: String?, for target: CompanionTarget) {
        let previous = draftEditTarget
        draftEditTarget = target
        defer { draftEditTarget = previous }
        drafts[target] = text
    }

    private func persistDraftChanges(from previous: [CompanionTarget: String]) {
        // @Observable routes the initializer's assignment through the property observer too.
        // Restoring a snapshot is a read, not a new edit to journal or debounce.
        guard didRestoreDrafts, let draftPersistence else { return }
        var changed = false
        if let target = draftEditTarget {
            if let before = previous[target], let after = drafts[target], before.utf8.elementsEqual(after.utf8) { return }
            if previous[target] == nil, drafts[target] == nil { return }
            draftPersistence.record(drafts[target], for: target)
            changed = true
        } else {
            // Preserve the dictionary API for bulk replacement and DEBUG fixtures.
            for (target, text) in drafts where previous[target]?.utf8.elementsEqual(text.utf8) != true {
                draftPersistence.record(text, for: target)
                changed = true
            }
            for target in previous.keys where drafts[target] == nil { draftPersistence.record(nil, for: target); changed = true }
        }
        if changed { scheduleDraftSave() }
    }

    /// Journal every edit immediately; encode the whole dictionary only after a pause.
    private func scheduleDraftSave() {
        guard draftPersistence != nil else { return }
        draftsNeedSaving = true
        draftSaveTask?.cancel()
        draftSaveTask = clock.after(.milliseconds(500)) { [weak self] in self?.flushDrafts() }
    }

    /// Synchronous durability boundary: backgrounding, leaving a chat, sending, or stopping.
    /// Read the current dictionary here so a canceled timer can never write an older draft.
    func flushDrafts() {
        draftSaveTask?.cancel()
        draftSaveTask = nil
        guard draftsNeedSaving else { return }
        draftsNeedSaving = false
        draftPersistence?.save(drafts)
    }

    func stop() { flushDrafts(); listeningTask?.cancel(); listeningTask = nil }

    func shutdown() {
        isShutDown = true
        for (_, observer) in artifactObservers.values { observer.finish() }
        artifactObservers.removeAll()
        loadChats(for: [])
        clearFileStatWork()
        stop()
        retiredSleepConfirmations.removeAll()
        projectAccessDefaults.removeAll()
        agentAccessDefaults.removeAll()
        accessDefaultGenerations.removeAll()
        pendingLinkedProjectStates.removeAll()
        linkedProjectStateSources.removeAll()
        providerV2Flows.removeAll()
        appUpdateAttempts.removeAll()
        appUpdateInFlight.removeAll()
        notices.removeAll { key, _ in
            switch key {
            case .appUpdate, .appUpdateCheck, .notSent, .grantAnswer, .grantRequestGone: true
            default: false
            }
        }
        pendingPolicyUpdates.removeAll()
        pendingRemoteWorkflows.removeAll(); remoteWorkflowOwners.removeAll()
        appUpdateChecksInFlight.removeAll()
        appUpdateCheckAttempts.removeAll()
        appUpdateChecksAlreadyRunning.removeAll()
        pendingCommandOwners.removeAll()
        approvalResponseOwners.removeAll()
        approvalAttempts.removeAll()
        grantAnswerAttempts.removeAll()
        grantRequestsInFlight.removeAll()
        var retiredHosts = hosts
        for index in retiredHosts.indices {
            retiredHosts[index].appUpdate = nil
            retiredHosts[index].appUpdateError = nil
            retiredHosts[index].appUpdateOutcome = nil
            retiredHosts[index].controlEpoch = nil
            retiredHosts[index].canControl = false
            retiredHosts[index].grantRequests.removeAll()
            retiredHosts[index].artifactPresentations.removeAll()
        }
        // Publish the fully retired snapshot after the shutdown fences and attempt cleanup above.
        if !retiredHosts.isEmpty { hosts = retiredHosts }
    }

    func agentBuffer(for target: CompanionTarget) async throws -> AnnexAgentBuffer {
        guard !isShutDown, host(for: target)?.connection.canOperate == true,
              agent(for: target)?.executionMode == "pty" else {
            throw CompanionServiceError.unavailable("Reconnect to the agent's terminal on your computer.")
        }
        return try await service.agentBuffer(for: target)
    }
    func sessions(for target: CompanionTarget) async throws -> [CompanionSessionSummary] { try await service.sessions(for: target) }
    func archive(for target: CompanionTarget, sessionID: String) throws -> CompanionArchiveTranscript {
        CompanionArchiveTranscript(reader: try service.archive(for: target, sessionID: sessionID))
    }

    func host(for target: CompanionTarget) -> CompanionHost? { hosts.first { $0.id == target.hostID } }

    /// Whether a terminal entry point shows, and whether it can open now (`terminal` v1).
    func terminalAvailability(_ scope: CompanionTerminalScope) -> CompanionTerminalAvailability {
        let hostState = hostState(forHostID: scope.hostID)
        let metadata = hostState.metadata
        let targetAgent = scope.agent.flatMap { agent(for: $0) }
        let hasProject = hostState.projectNames[scope.projectID] != nil
        return .of(scope, metadata: metadata, agent: targetAgent, hasProject: hasProject)
    }
    /// A terminal on the desktop, not yet started.
    func makeTerminal(_ scope: CompanionTerminalScope) throws -> CompanionTerminalSession {
        let host = hosts.first { $0.id == scope.hostID }
        return CompanionTerminalSession(scope: scope, title: CompanionTerminalSession.title(for: scope, host: host), channel: try service.terminal(scope))
    }
    func agent(for target: CompanionTarget) -> CompanionAgent? { agentState(for: target).agent }
    /// Navigation must not call an unknown target unavailable while its desktop is still synchronizing.
    func isAgentLoading(_ target: CompanionTarget) -> Bool {
        guard let host = hostMetadata(for: target) else { return false }
        guard agent(for: target) == nil else { return false }
        if host.isDispatcher(target), !host.dispatcherEnabled { return false }
        return !host.hasLoadedCatalog || !host.connection.canOperate || (host.isDispatcher(target) && host.dispatcherIsLoading)
    }
    /// The target is its desktop's Dispatcher, by the project id the desktop gives it.
    func isDispatcher(_ target: CompanionTarget) -> Bool { hostMetadata(for: target)?.isDispatcher(target) == true }
    /// True when `target` is the Dispatcher Chat on a host with a live voice call starting or active (#5929).
    /// Non-Dispatcher targets short-circuit without observing `dispatcherVoiceCallActive`.
    func isDispatcherVoiceLocked(_ target: CompanionTarget) -> Bool {
        guard isDispatcher(target) else { return false }
        return hostState(forHostID: target.hostID).dispatcherVoiceCallActive
    }
    @ObservationIgnored private var timelineProjections: [CompanionTarget: CompanionTimelineProjection] = [:]
    func timelineProjection(for target: CompanionTarget) -> CompanionTimelineProjection {
        if let projection = timelineProjections[target] { return projection }
        let projection = CompanionTimelineProjection(); timelineProjections[target] = projection; return projection
    }
    func timelineRows(for target: CompanionTarget) -> [CompanionTimelineRow] {
        return timelineProjection(for: target).rows(for: conversation(for: target))
    }
    /// Transcript-scoped rows that observe `structuralRevision` so pure in-place streaming deltas
    /// feed the off-main markdown worker directly and wake the transcript once on receipt (Refs #1252).
    func transcriptTimelineRows(for target: CompanionTarget) -> [CompanionTimelineRow] {
        return timelineProjection(for: target).rows(for: transcriptConversation(for: target))
    }

    #if canImport(Darwin)
    /// The view supplies its prepared handle. This body-reachable timing path never
    /// resolves a target, hashes an identity or admits/allocates a new counter.
    func transcriptTimelineRows(for target: CompanionTarget, performanceCounter: AnnexPerformanceCounter?) -> [CompanionTimelineRow] {
        let performanceStart = CompanionPerformance.begin(); defer { CompanionPerformance.endProjection(counter: performanceCounter, since: performanceStart) }
        return transcriptTimelineRows(for: target)
    }
    #endif

    @ObservationIgnored private var readingBookmarks: [CompanionTarget: CompanionReadingBookmark] = [:]
    func readingBookmark(for target: CompanionTarget) -> CompanionReadingBookmark {
        if let bookmark = readingBookmarks[target] { return bookmark }
        let bookmark = CompanionReadingBookmark(); readingBookmarks[target] = bookmark; return bookmark
    }

    private struct TranscriptKey: Hashable { var target: CompanionTarget; var sessionID: String? }
    @ObservationIgnored private var transcriptExpansions: [TranscriptKey: CompanionTranscriptExpansion] = [:]
    func transcriptExpansion(for target: CompanionTarget, sessionID: String? = nil) -> CompanionTranscriptExpansion {
        let key = TranscriptKey(target: target, sessionID: sessionID)
        if let expansion = transcriptExpansions[key] { return expansion }
        let expansion = CompanionTranscriptExpansion(); transcriptExpansions[key] = expansion; return expansion
    }

    func conversation(for target: CompanionTarget) -> CompanionConversation {
        conversationState(for: target).observeSnapshot()
        return conversations[target] ?? .init()
    }
    func transcriptConversation(for target: CompanionTarget) -> CompanionConversation {
        conversationState(for: target).observeTranscriptSnapshot()
        return conversations[target] ?? .init()
    }
    func liveConversationRevision(for target: CompanionTarget) -> UInt64 { conversationState(for: target).liveRevision }
    func canOperate(_ target: CompanionTarget) -> Bool {
        !isShutDown && !dispatcherRecoveryUnknown.contains(target) && !hasPendingExecutionPolicyUpdate(target) && settingsMutationOwners[target] == nil && !sleepRequests.contains(target) && !hasPendingProviderAction(target) && hostMetadata(for: target)?.connection.canOperate == true && !conversationDecisions(for: target).requiresResync && !conversationDecisions(for: target).isLoading
    }
    /// Shares use the same pending-command exclusion as the composer. A connection or session
    /// change before admission is a proven non-send, not permission to start another conversation.
    func executeShare(_ command: AnnexCommand, target: CompanionTarget,
                      transport: any AnnexTransporting) async throws -> AnnexCommandReceipt {
        guard case .send(let agentID, let sessionID, _, _, _) = command.kind,
              agentID == target.agentID, isDispatcher(target), canSend(target),
              conversation(for: target).sessionID == sessionID,
              let owner = reserveCommand(target) else { throw AnnexTransportError.commandNotSent }
        defer { releaseCommand(target, owner: owner) }
        return try await transport.execute(command)
    }
    func canWake(_ target: CompanionTarget) -> Bool {
        return canOperate(target) && !pendingCommands.contains(target) && agent(for: target)?.capabilities.contains(.wake) == true
    }
    /// The ways to wake this agent: Wake & Resume only when it has a session to resume, and Start New Session.
    func wakeChoices(for target: CompanionTarget) -> [CompanionWakeChoice] {
        CompanionWakeChoice.choices(hasSession: agent(for: target)?.hasSession)
    }
    /// A sleeping durable agent on a connected desktop, which a long-press can offer to wake before its chat is read.
    func mayWake(_ target: CompanionTarget) -> Bool {
        guard !sleepRequests.contains(target), !hasPendingProviderAction(target), !hasPendingExecutionPolicyUpdate(target) else { return false }
        guard let agent = agent(for: target), !agent.isQuick, agent.status == .sleeping || agent.status == .stopped else { return false }
        return hostMetadata(for: target)?.connection.canOperate == true && !pendingCommands.contains(target)
            && (!conversationChrome(for: target).isLoaded || agent.capabilities.contains(.wake))
    }
    func wake(_ target: CompanionTarget, _ choice: CompanionWakeChoice = .wake) async {
        // From a row's menu the chat may not be read yet, and only its snapshot says whether waking is allowed.
        if !conversation(for: target).isLoaded { await load(target) }
        guard canWake(target) else { return }
        guard let commandOwner = reserveCommand(target) else { return }
        notices[.operation(target)] = nil
        defer { releaseCommand(target, owner: commandOwner) }
        do {
            try await service.wake(target, resume: choice.resume, clientCommandID: UUID().uuidString)
            guard ownsCommand(target, owner: commandOwner) else { return }
            await load(target, force: true)
        } catch {
            guard ownsCommand(target, owner: commandOwner) else { return }
            fail(error, for: target); await load(target, force: true)
        }
    }
    /// An archive supplies its own snapshot hints; it never updates or inherits the live conversation's policy.
    func statFiles(_ paths: [String], target: CompanionTarget) async throws -> Set<String> {
        guard host(for: target)?.canControl == true, richContentAvailable(for: target) else { return [] }
        return try await service.statFiles(paths, target: target)
    }
    private func fileStatContext(for target: CompanionTarget) -> CompanionFileStatContext? {
        guard let conversation = conversations[target] else { return nil }
        var context = CompanionFileStatContext(sessionID: conversation.sessionID, loaded: conversation.isLoaded)
        if context.loaded { context.rules = fileLinkRules[target] ?? .init() }
        return context
    }
    private func refreshFileStatContext(for target: CompanionTarget) {
        let context = fileStatContext(for: target)
        guard context != fileStatContexts[target] else { return }
        for scope in Array(fileStatWork.keys) where scope.target == target { retireFileStatScope(scope) }
        fileStatContexts[target] = context
    }
    private func reconcileFileStatHosts(previous: [CompanionHost]) {
        guard !isShutDown else { return }
        // Reconnects in the same epoch keep metadata. Other hosts' changes cannot flush this chat.
        for old in previous {
            let new = hosts.first(where: { $0.id == old.id })
            if new == nil || old.controlEpoch != new?.controlEpoch || (old.canControl && new?.canControl != true)
                || (old.richContentAvailable == true && new?.richContentAvailable != true) {
                clearFileStatWork(hostID: old.id)
            }
        }
        let ids = Set(hosts.map(\.id))
        for host in hosts where fileStatTrust[host.id] == nil { fileStatTrust[host.id] = UUID() }
        if fileStatTrust.keys.contains(where: { !ids.contains($0) }) { fileStatTrust = fileStatTrust.filter { ids.contains($0.key) } }
    }
    func invalidateFileStatsForPairing(hostID: String, inProgress: Bool = false) {
        // No stat may run between receiving new credentials and installing their registration.
        if inProgress { fileStatPairingsInFlight.insert(hostID) }
        else { fileStatPairingsInFlight.remove(hostID) }
        clearFileStatWork(hostID: hostID)
    }
    private func clearFileStatWork(hostID: String? = nil) {
        for scope in Array(fileStatWork.keys) where hostID == nil || scope.target.hostID == hostID { retireFileStatScope(scope) }
        if let hostID { fileStatTrust[hostID] = UUID() }
        else { fileStatTrust.removeAll(); fileStatPairingsInFlight.removeAll() }
    }
    func fileStatScope(for target: CompanionTarget, rules: CompanionFileLinkRules? = nil, sessionID: String? = nil) -> CompanionFileStatScope? {
        guard !isShutDown, !fileStatPairingsInFlight.contains(target.hostID), let trust = fileStatTrust[target.hostID],
              let host = hostMetadata(for: target), host.canControl, host.richContentAvailable == true else { return nil }
        let context = fileStatContexts[target] ?? .init()
        return .init(target: target, sessionID: sessionID ?? context.sessionID, rules: rules ?? context.rules,
                     epoch: host.controlEpoch, trust: trust, context: context)
    }
    private func validFileStatScope(_ scope: CompanionFileStatScope) -> Bool {
        guard let current = fileStatScope(for: scope.target, rules: scope.rules, sessionID: scope.sessionID) else { return false }
        return current == scope
    }
    func confirmedRawFilePaths(in scope: CompanionFileStatScope?) -> Set<CompanionRawPath> {
        guard let scope, validFileStatScope(scope) else { return [] }
        return confirmedFileStats[scope] ?? []
    }
    func confirmedFilePaths(in scope: CompanionFileStatScope?) -> Set<String> {
        Set(confirmedRawFilePaths(in: scope).map(\.string))
    }
    func fileStatRevision(in scope: CompanionFileStatScope?) -> UInt64 {
        guard let scope, validFileStatScope(scope) else { return 0 }
        return fileStatRevisions[scope] ?? 0
    }
    #if DEBUG
    func fileStatRequestsAreIdle(in scope: CompanionFileStatScope) -> Bool {
        fileStatWork[scope]?.requests.isEmpty != false
    }
    #endif
    func retireFileStatScope(_ scope: CompanionFileStatScope) {
        if let work = fileStatWork.removeValue(forKey: scope) { work.worker?.cancel(); work.queuedWorker?.cancel() }
        if confirmedFileStats[scope] != nil { confirmedFileStats[scope] = nil }
        if fileStatRevisions[scope] != nil { fileStatRevisions[scope] = nil }
    }
    /// Visible-row leases share one bounded worker. Cached returns have no debounce or writes.
    func requestFileStats(_ paths: [String], in scope: CompanionFileStatScope) async {
        guard !Task.isCancelled, validFileStatScope(scope), !paths.isEmpty else { return }
        var seen = Set<CompanionRawPath>()
        let paths = Array(paths.filter { seen.insert(CompanionRawPath($0)).inserted }.prefix(CompanionFileStatCache.capacity))
        if let work = fileStatWork[scope], paths.allSatisfy({ work.cache.hasAnswer($0) }) { return }
        if fileStatWork[scope] == nil {
            // Bound all sessions/archives together, not just each individual conversation.
            if fileStatWork.count >= 8, let oldest = fileStatWork.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
                retireFileStatScope(oldest)
            }
            fileStatWork[scope] = .init()
        }
        fileStatClock &+= 1
        let lease = UUID()
        fileStatWork[scope]?.lastUsed = fileStatClock
        fileStatWork[scope]?.requests[lease] = paths
        scheduleFileStats(in: scope)
        await withTaskCancellationHandler {
            // A generation event can queue one new demand while this lease is
            // mounted. Join that demand too; replies themselves schedule nothing.
            while fileStatWork[scope]?.requests[lease] != nil,
                  let worker = fileStatWork[scope]?.queuedWorker ?? fileStatWork[scope]?.worker {
                await worker.value
                if Task.isCancelled { break }
            }
        } onCancel: { [self] in
            Task { @MainActor [weak self] in self?.releaseFileStatLease(lease, in: scope) }
        }
        releaseFileStatLease(lease, in: scope)
    }
    private func advanceFileStats(for target: CompanionTarget) {
        for scope in Array(fileStatWork.keys) where scope.target == target && scope.sessionID == conversation(for: target).sessionID {
            fileStatWork[scope]?.cache.advanceRevision()
            fileStatRevisions[scope] = fileStatWork[scope]?.cache.revision
            scheduleFileStats(in: scope)
        }
    }
    private func scheduleFileStats(in scope: CompanionFileStatScope) {
        guard let work = fileStatWork[scope], !work.requests.isEmpty, work.queuedWorker == nil else { return }
        if work.worker != nil && work.workerRevision == work.cache.revision { return }
        let previous = work.worker
        let generation = work.generation
        let clock = clock
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            await previous?.value
            do { try await clock.sleep(.milliseconds(150)) } catch { return }
            guard let self, self.fileStatWork[scope]?.generation == generation,
                  let queued = self.fileStatWork[scope]?.queuedWorker else { return }
            self.fileStatWork[scope]?.worker = queued
            self.fileStatWork[scope]?.queuedWorker = nil
            self.fileStatWork[scope]?.workerID = id
            let revision = self.fileStatWork[scope]!.cache.revision
            self.fileStatWork[scope]?.workerRevision = revision
            await self.performFileStats(in: scope, generation: generation, workerID: id, revision: revision)
        }
        fileStatWork[scope]?.queuedWorker = task
    }
    private static func filePaths(in items: [CompanionTimelineItem], completed: Bool) -> Set<String> {
        Set(items.flatMap { item -> [String] in
            guard case .tool(let tool) = item,
                  completed ? tool.state == .completed : tool.state == .running else { return [] }
            return CompanionContentReference.references(in: item).flatMap { reference -> [String] in
                guard case .file = reference else { return [] }
                return reference.statPaths()
            }
        })
    }
    /// Live rich-event timelines also contain appends and tool progress; neither
    /// replaces the observations against which an in-flight stat was admitted.
    static func replacesFileStatContent(_ previous: [CompanionTimelineItem], with incoming: [CompanionTimelineItem]) -> Bool {
        let next = Dictionary(incoming.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
        for old in previous {
            guard let new = next[old.id] else { return true }
            switch (old, new) {
            case (.message(let before), .message(let after)):
                // A streamed chunk carries the append witness, so only an unwitnessed rewrite reads both texts.
                var extends = before.streamRevision.isExtended(by: after.streamRevision)
                if !extends {
                    CompanionStreamWork.record?(.scannedBytes(before.streamRevision.byteCount))
                    extends = after.text.hasPrefix(before.text)
                }
                if !extends || !before.images.allSatisfy({ after.images.contains($0) }) { return true }
            default: break
            }
        }
        return false
    }
    private func reconcileFileStatsAfterHistory(_ previous: [CompanionTimelineItem], target: CompanionTarget, replacement: Bool = true) {
        let items = conversation(for: target).items
        if replacement || Self.fileStatToolsChanged(previous, items) { advanceFileStats(for: target) }
    }
    private static func fileStatToolChanged(previous: CompanionTool?, incoming: CompanionTool) -> Bool {
        if incoming.state == .completed { return previous?.state != .completed }
        if incoming.state == .running {
            if let previous, previous.state == .running, previous.hasRawEqualFileInputs(to: incoming) {
                return false
            }
            let before = previous.map { Self.filePaths(in: [.tool($0)], completed: false) } ?? []
            let after = Self.filePaths(in: [.tool(incoming)], completed: false)
            return Set(before.map { Array($0.utf8) }) != Set(after.map { Array($0.utf8) })
        }
        return false
    }
    private static func fileStatToolsChanged(_ previous: [CompanionTimelineItem], _ next: [CompanionTimelineItem]) -> Bool {
        let old = Dictionary(previous.compactMap { item -> (String, CompanionTool)? in
            guard case .tool(let tool) = item else { return nil }; return (tool.id, tool)
        }, uniquingKeysWith: { _, newer in newer })
        for item in next {
            guard case .tool(let tool) = item else { continue }
            if fileStatToolChanged(previous: old[tool.id], incoming: tool) { return true }
        }
        return false
    }
    private func releaseFileStatLease(_ lease: UUID, in scope: CompanionFileStatScope) {
        guard fileStatWork[scope]?.requests.removeValue(forKey: lease) != nil else { return }
        if fileStatWork[scope]?.requests.isEmpty == true {
            fileStatWork[scope]?.worker?.cancel()
            fileStatWork[scope]?.queuedWorker?.cancel()
            fileStatWork[scope]?.worker = nil
            fileStatWork[scope]?.queuedWorker = nil
            fileStatWork[scope]?.workerID = nil
            fileStatWork[scope]?.workerRevision = nil
            if var work = fileStatWork[scope] {
                work.cache.cancel(generation: work.generation)
                work.generation = work.cache.begin()
                fileStatWork[scope] = work
                if (fileStatRevisions[scope] ?? 0) != work.cache.revision { fileStatRevisions[scope] = work.cache.revision }
            }
        }
    }
    private func performFileStats(in scope: CompanionFileStatScope, generation: UUID, workerID: UUID, revision: UInt64) async {
        defer {
            if fileStatWork[scope]?.workerID == workerID {
                fileStatWork[scope]?.worker = nil
                fileStatWork[scope]?.workerID = nil
                fileStatWork[scope]?.workerRevision = nil
            }
        }
        while !Task.isCancelled, validFileStatScope(scope), fileStatWork[scope]?.generation == generation {
            let paths = fileStatWork[scope]?.requests.values.flatMap { $0 } ?? []
            let now = clock.monotonicNow()
            let batch = fileStatWork[scope]?.cache.nextBatch(paths, generation: generation, revision: revision, now: now) ?? []
            if batch.isEmpty {
                guard let deadline = fileStatWork[scope]?.cache.nextAdmissionDeadline(paths, revision: revision, now: now) else { return }
                do { try await clock.sleep(.seconds(max(0.001, deadline - now))) } catch { return }
                continue
            }
            let authority = fileStatWork[scope]?.cache.authority(for: batch) ?? [:]
            let confirmed: Set<String>
            do { confirmed = try await service.statFiles(batch, target: scope.target) }
            catch { confirmed = [] } // unavailable remains plain text, without retry storms
            guard !Task.isCancelled, validFileStatScope(scope), fileStatWork[scope]?.generation == generation else { return }
            fileStatWork[scope]?.cache.complete(batch, confirmed: confirmed, generation: generation, authority: authority)
            let next = fileStatWork[scope]?.cache.confirmedRawPaths ?? []
            if (confirmedFileStats[scope] ?? []) != next { confirmedFileStats[scope] = next }
        }
    }
    /// Speculative file reads can preflight desktop size and bound the JSON response. Ordinary
    /// human-opened previews omit the limit and retain their established per-kind bounds.
    func content(_ reference: CompanionContentReference, target: CompanionTarget, fileLinkRules archiveLinkRules: CompanionFileLinkRules? = nil, maximumFileBytes: Int? = nil) async throws -> CompanionContent {
        if case .localImage(let id) = reference {
            // The phone's own copy of an image it sent: no desktop setting or connection needed.
            guard let image = messageImage(id: id, target: target), let local = image.local else {
                throw CompanionServiceError.unavailable("This image is no longer on your device.")
            }
            return .init(kind: "image", name: image.name ?? "Image", mimeType: image.mimeType, bytes: local.data)
        }
        guard let host = host(for: target), host.connection.canOperate else { throw CompanionServiceError.unavailable("Reconnect to your computer to view this content.") }
        guard host.richContentAvailable == true else {
            throw CompanionServiceError.unavailable(richContentUnavailableMessage(for: target))
        }
        if !reference.isOffered(rules: archiveLinkRules ?? fileLinkRules(for: target)) {
            throw CompanionServiceError.unavailable("This conversation can't preview that file. Refresh the conversation or open it on \(host.name).")
        }
        let reference = reference.markdownLineTarget?.reference ?? reference
        switch reference {
        case .link(let href): return try await linkContent(href, target: target, maximumFileBytes: maximumFileBytes)
        // Preserve the current resolver requirement for every code-span file path.
        case .file(let path): return try await linkContent(path, target: target, maximumFileBytes: maximumFileBytes)
        default:
            if let maximumFileBytes { return try await service.content(reference, target: target, maximumBytes: maximumFileBytes) }
            return try await service.content(reference, target: target)
        }
    }
    /// A chat link, a code-span path, or an entry of a folder the desktop listed, resolved on the desktop first (`chatLinks` v1).
    /// Entries skip the conversation's path hints: the desktop listed them and still authorizes every read.
    /// `admit` may refuse the desktop's resolved target before anything is read; the read then uses exactly that target's path.
    func linkContent(_ href: String, target: CompanionTarget, maximumFileBytes: Int? = nil, htmlSibling: Bool = false,
                     admit: @MainActor (CompanionLinkTarget) throws -> Void = { _ in }) async throws -> CompanionContent {
        let host = try linkHost(for: target)
        return try await CompanionContentReference.open(link: href, hostName: host.name, maximumFileBytes: maximumFileBytes, resolve: {
            let resolved = try await service.resolveLink($0, target: target)
            try admit(resolved)
            return resolved
        }, load: { reference in
            if htmlSibling { return try await service.htmlSiblingContent(reference, target: target) }
            if let maximumFileBytes { return try await service.content(reference, target: target, maximumBytes: maximumFileBytes) }
            return try await service.content(reference, target: target)
        })
    }
    /// What a link names on the desktop, without reading it.
    func resolveLink(_ href: String, target: CompanionTarget) async throws -> CompanionLinkTarget {
        _ = try linkHost(for: target)
        return try await service.resolveLink(href, target: target)
    }
    private func linkHost(for target: CompanionTarget) throws -> CompanionHost {
        guard let host = host(for: target), host.connection.canOperate else { throw CompanionServiceError.unavailable("Reconnect to your computer to view this content.") }
        guard host.richContentAvailable == true else {
            throw CompanionServiceError.unavailable(richContentUnavailableMessage(for: target))
        }
        guard host.canControl else { throw CompanionServiceError.noControl }
        return host
    }
    func richContentAvailable(for target: CompanionTarget) -> Bool { hostMetadata(for: target)?.richContentAvailable == true }
    func richContentUnavailableMessage(for target: CompanionTarget) -> String {
        let host = hostMetadata(for: target)
        return CompanionContentReference.richContentUnavailableMessage(hostName: host?.name ?? "your computer", enabled: host?.richContentAvailable)
    }
    func fileLinkRules(for target: CompanionTarget) -> CompanionFileLinkRules {
        fileStatContexts[target]?.rules ?? .init()
    }
    func canSend(_ target: CompanionTarget) -> Bool {
        guard canOperate(target), !isDispatcherVoiceLocked(target), !pendingCommands.contains(target), let agent = agent(for: target) else { return false }
        return agent.status == .working ? !agent.capabilities.intersection([.steer, .queue]).isEmpty : agent.capabilities.contains(.chat)
    }

    /// Limits for the attach button. It shows only when the desktop takes uploads and the agent's live session takes images.
    func attachmentLimits(for target: CompanionTarget) -> CompanionAttachmentLimits? {
        guard let limits = hostMetadata(for: target)?.attachments, agent(for: target)?.capabilities.contains(.images) == true,
              imagesRefused[target] != (conversationDecisions(for: target).sessionID ?? "") else { return nil }
        return limits
    }
    func addAttachments(_ images: [CompanionImageAttachment], to target: CompanionTarget) {
        guard !isDispatcherVoiceLocked(target), let limits = attachmentLimits(for: target), !images.isEmpty else { return }
        let current = attachmentDrafts[target] ?? []
        attachmentDrafts[target] = current + images.prefix(max(0, limits.maxCount - current.count))
    }
    func removeAttachment(_ id: String, from target: CompanionTarget) {
        attachmentDrafts[target]?.removeAll { $0.id == id }
    }
    func reportAttachmentProblem(_ text: String, target: CompanionTarget) { notices[.operation(target)] = text }

    /// Synchronous cache lookup for already-fetched or local message image bytes so remounted
    /// settled rows render without a placeholder flash (Refs #1313).
    /// Synchronously returns the cached image byte container when already held locally or fetched remotely.
    func cachedImageBytes(_ image: CompanionMessageImage, target: CompanionTarget) -> CompanionImageBytes? {
        if let local = image.local { return local }
        guard let reference = image.mediaRef, richContentAvailable(for: target), host(for: target)?.connection.canOperate == true else { return nil }
        return remoteImages[reference]
    }

    /// The byte container behind a message image: the phone's own copy, or the desktop's when its Rich chat content is on.
    func imageBytes(_ image: CompanionMessageImage, target: CompanionTarget) async -> CompanionImageBytes? {
        if let local = image.local { return local }
        guard let reference = image.mediaRef, richContentAvailable(for: target), host(for: target)?.connection.canOperate == true else { return nil }
        if let cached = remoteImages[reference] { return cached }
        guard let content = try? await service.content(.image(reference), target: target), content.kind == "image",
              let data = content.bytes else { return nil }
        let box = CompanionImageBytes(data)
        remoteImages[reference] = box
        remoteImageOrder.removeAll { $0 == reference }
        remoteImageOrder.append(reference)
        while remoteImageOrder.count > 24 { remoteImages.removeValue(forKey: remoteImageOrder.removeFirst()) }
        return box
    }

    private func messageImage(id: String, target: CompanionTarget) -> CompanionMessageImage? {
        for case .message(let message) in conversation(for: target).items {
            if let image = message.images.first(where: { $0.id == id }) { return image }
        }
        return nil
    }

    /// Under memory pressure, frees the fetched images of chats that aren't open: up to 24 of 8 MiB each. An open
    /// chat's images keep their own bytes, and reopening another chat reads its images again.
    func purgeRemoteImages() {
        remoteImages.removeAll()
        remoteImageOrder.removeAll()
    }

    /// A read from before recovery no longer owns the spinner or the conversation.
    /// Its HTTP completion may arrive later; the generation guard in load rejects it.
    private func retireHistoryLoads(hostID: String, includeStartupReads: Bool) {
        for target in conversations.keys where target.hostID == hostID && conversations[target]?.isLoading == true {
            if !includeStartupReads && historyGenerations[target]?.beganWithOperableConnection != true { continue }
            historyGenerations[target] = nil
            conversations[target]?.isLoading = false
            conversations[target]?.requiresResync = true
        }
        // An older page being read can't join what the next connection brings.
        for target in conversations.keys where target.hostID == hostID && conversations[target]?.isLoadingEarlier == true {
            conversations[target]?.earlierLoad = nil
        }
    }

    func load(_ target: CompanionTarget, force: Bool = false) async {
        guard force || (!conversation(for: target).isLoaded && !conversation(for: target).isLoading) else { return }
        guard !historyReadIsDeferred(target) else { return }
        await finishLoad(target, owner: beginLoad(target))
    }

    /// Loads the chats behind the Needs you cards. Computers don't wait for each other, and each is asked for at most two
    /// chats at a time, so an Allow or Deny doesn't queue behind them. A new list replaces the one still waiting, but a
    /// read in flight always finishes: cancelling it would leave its card empty. A Dispatcher helper has no chat to load.
    func loadChats(for items: [CompanionAttentionItem]) {
        let chats = Dictionary(grouping: items.filter { $0.dispatcherHelperPermission == nil && $0.grantRequest?.showsWithoutAgent != true }.map(\.agent.id), by: \.hostID)
        // A computer that left the list may have dropped its connection, with its reads stuck until they time out.
        // Its queue goes too, so those reads don't count against the computer when it returns.
        for (hostID, queue) in chatQueues where chats[hostID] == nil { queue.waiting = []; chatQueues[hostID] = nil }
        for (hostID, waiting) in chats {
            let queue = chatQueues[hostID] ?? ChatQueue()
            chatQueues[hostID] = queue
            queue.waiting = waiting
            while queue.loops < 2 {
                queue.loops += 1
                Task {
                    while let target = queue.waiting.first { queue.waiting.removeFirst(); await load(target) }
                    queue.loops -= 1
                }
            }
        }
    }

    /// No history read while the desktop is reconnecting, offline or failed: with no live connection it could only wait
    /// out the request timeout. Items, `isLoaded` and any error stay as they are. The conversation is left needing a resync,
    /// so it never looks current, and the reconnect reloads it: the selection as soon as its desktop can serve history,
    /// another open conversation once connected. A read already in flight keeps its ownership.
    /// Connecting and synchronizing still read, as before, and so does a desktop whose connection is live but whose
    /// catalog refresh failed (`catalogRefreshFailed`).
    private func historyReadIsDeferred(_ target: CompanionTarget) -> Bool {
        guard let host = host(for: target) else { return false }
        switch host.connection {
        case .reconnecting, .offline: break
        case .failed where !host.catalogRefreshFailed: break
        default: return false
        }
        if !conversation(for: target).isLoading { conversations[target, default: .init()].requiresResync = true }
        return true
    }

    /// A conversation coming on screen. A load already in flight owns it, so opening never issues a second read.
    func loadOnOpen(_ target: CompanionTarget) async {
        let current = conversation(for: target)
        guard !current.isLoading else { return }
        await load(target, force: current.requiresResync)
    }

    /// The reconnect rule, in one place: the selected conversation, when a resync left it stale, reloads as soon as
    /// its desktop can serve history. That is before the catalog refresh finishes, and again on becoming connected
    /// if that earlier read failed. Commands still wait for `canOperate`, which also needs this reload to finish.
    private func reloadSelectionIfStale() {
        guard !isShutDown, let target = selection, host(for: target)?.canReadHistory == true else { return }
        let current = conversation(for: target)
        guard current.requiresResync, !current.isLoading else { return }
        // Marked loading now, before any suspension, so no other trigger can start a second read.
        let owner = beginLoad(target)
        Task { await finishLoad(target, owner: owner) }
    }

    private func beginLoad(_ target: CompanionTarget) -> HistoryLoadOwner {
        let generation = HistoryLoadOwner(beganWithOperableConnection: host(for: target)?.canReadHistory == true)
        historyGenerations[target] = generation
        conversations[target, default: .init()].isLoading = true
        conversations[target, default: .init()].error = nil
        // The reload replaces what an older page would join.
        if conversations[target]?.earlierLoad != nil { conversations[target]?.earlierLoad = nil }
        return generation
    }

    /// Adds the page before the oldest message shown, one at a time. `whenReady` lets a reader finish scrolling before
    /// the page appears; if it throws, or the task is cancelled, the page is dropped. `joined` runs in the same update as
    /// the new rows, with the rows from before them, and not for a page that changes none.
    func loadEarlier(for target: CompanionTarget, whenReady: @MainActor () async throws -> Void = {},
                     joined: @MainActor ([CompanionTimelineRow]) -> Void = { _ in }) async {
        guard !isShutDown, let current = conversations[target], current.isLoaded, !current.isLoading, !current.isLoadingEarlier,
              current.hasEarlierMessages, current.hasRoomForEarlier,
              let sessionID = current.sessionID, var before = current.nextBeforeSequence else { return }
        let load = UUID()
        func ownsLoad() -> Bool { conversations[target]?.earlierLoad == load }
        conversations[target]?.earlierLoad = load
        conversations[target]?.earlierError = nil
        do {
            // Some pages have nothing to read, such as a run of usage reports or tool calls. Don't stop on those.
            for _ in 0..<Self.maximumEarlierReads {
                let page = try await service.earlierHistory(for: target, sessionID: sessionID, before: before) {
                    try await whenReady()
                    try Task.checkCancellation()
                    guard ownsLoad() else { throw CancellationError() }
                }
                guard ownsLoad() else { return }
                joinEarlier(page, to: target, joined: joined)
                let addedSomethingToRead = page.items.contains { if case .tool = $0 { false } else { true } }
                guard !addedSomethingToRead, conversations[target]?.hasRoomForEarlier == true,
                      let next = page.nextBeforeSequence, next < before else { break }
                before = next
            }
            conversations[target]?.earlierLoad = nil
        } catch {
            guard ownsLoad() else { return }
            conversations[target]?.earlierLoad = nil
            if !(error is CancellationError), !Task.isCancelled { conversations[target]?.earlierError = error.localizedDescription }
        }
    }
    private static let maximumEarlierReads = 5

    /// Internal for tests, which join a page the store's events haven't caught up with.
    func joinEarlier(_ page: CompanionEarlierHistory, to target: CompanionTarget, joined: ([CompanionTimelineRow]) -> Void) {
        guard var current = conversations[target] else { return }
        let previous = current.items, rows = timelineRows(for: target)
        let shown = Set(previous.map(\.id))
        let added = Self.carryingLocalImages(page.items.filter { !shown.contains($0.id) }, from: previous)
        let completed = Dictionary(Self.carryingLocalImages(page.completed, from: previous).map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
        current.hasEarlierMessages = page.hasEarlierMessages
        current.nextBeforeSequence = page.nextBeforeSequence
        if let sequence = page.lastSequence {
            for item in added { current.earlierRows[item.id] = sequence }
            for id in completed.keys { current.completedRows[id] = sequence }
        }
        // A page of usage reports, say. With no new layout to come, a reader told of it would wait for one.
        guard !added.isEmpty || previous.contains(where: { item in completed[item.id].map { $0 != item } ?? false }) else {
            conversations[target] = current
            return
        }
        let acknowledged = Set(added.compactMap { item -> String? in
            if case .message(let message) = item { return message.clientCommandID }; return nil
        })
        let kept = previous.compactMap { item -> CompanionTimelineItem? in
            // A send whose outcome wasn't known turns out to have arrived.
            if case .message(let message) = item, message.delivery != .confirmed,
               let commandID = message.clientCommandID, acknowledged.contains(commandID) { return nil }
            return completed[item.id] ?? item
        }
        // `historyRevision` stays: a new one restores the reading position as if the chat had just opened.
        current.items = added + kept
        conversations[target] = current
        if Self.replacesFileStatContent(previous.filter { completed[$0.id] != nil }, with: page.completed) { advanceFileStats(for: target) }
        refreshHomeDecisionItems(current.items, for: target)
        joined(rows)
    }

    /// `rereadAfterChange` is set on the one read that follows a `chat_read_changed` refusal, so a second refusal in a
    /// row is shown rather than read again.
    private func finishLoad(_ target: CompanionTarget, owner generation: HistoryLoadOwner, rereadAfterChange: Bool = false) async {
        // A load retired before its task first ran (a reconnect's reload that the failure behind it ended) reads nothing:
        // its read would supersede a newer load's at the service and fail that load instead.
        guard historyGenerations[target] == generation else { return }
        do {
            var history = try await service.history(for: target)
            guard historyGenerations[target] == generation else { return }
            var current = conversation(for: target)
            let previousItems = current.items
            if current.sessionID != history.sessionID { clearFullReviews(target) }
            fileLinkRules[target] = history.fileLinkRules
            if let capabilities = history.capabilities { setCapabilities(capabilities, for: target) }
            history.items = Self.carryingLocalImages(history.items, from: current.items)
            // Preserve local messages whose command has not yet appeared in server history.
            let acknowledged = Set(history.items.compactMap { item -> String? in
                guard case .message(let message) = item else { return nil }
                return message.clientCommandID
            })
            let local = current.items.filter { item in
                guard case .message(let message) = item, let commandID = message.clientCommandID else { return false }
                return message.delivery != .confirmed && !acknowledged.contains(commandID)
            }
            // Do not overwrite events received while a history request was in flight.
            var replacesHistory = true
            if history.sessionID == current.sessionID,
               let historySequence = history.lastSequence, let currentSequence = current.lastSequence,
               currentSequence > historySequence {
                replacesHistory = false
                let currentByID = Dictionary(current.items.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
                let historyIDs = Set(history.items.map(\.id))
                current.items = history.items.map { currentByID[$0.id] ?? $0 } + current.items.filter { !historyIDs.contains($0.id) }
                current.isLoading = false
                current.isLoaded = true
                current.hasEarlierMessages = history.hasEarlierMessages
                current.nextBeforeSequence = history.nextBeforeSequence
                current.earlierError = nil
                current.requiresResync = false
                current.error = nil
            } else {
                let joined = history.sessionID == current.sessionID ? (current.earlierRows, current.completedRows) : ([:], [:])
                current = .init(items: history.items + local, isLoading: false, isLoaded: true,
                                hasEarlierMessages: history.hasEarlierMessages, nextBeforeSequence: history.nextBeforeSequence,
                                lastSequence: history.lastSequence, sessionID: history.sessionID)
                (current.earlierRows, current.completedRows) = joined
            }
            current.historyRevision = UUID()
            conversations[target] = current
            reconcileFileStatsAfterHistory(previousItems, target: target)
            refreshHomeDecisionItems(current.items, for: target)
            reconcileDecisionNotices(authoritativeTarget: replacesHistory ? target : nil)
        } catch {
            guard historyGenerations[target] == generation else { return }
            // The chat changed under the read, and the desktop built no page from it. While this load still owns the
            // conversation (it is loading, and was neither retired nor replaced) and the desktop can serve history, read
            // once more under a new owner. The last-good items stay, marked stale, with no error. Otherwise, as any failure.
            // `isLoading` is defence in depth: while the owner guard above holds, nothing has cleared it, so it is redundant.
            if error is CompanionHistoryReadChanged, !rereadAfterChange, !isShutDown,
               conversation(for: target).isLoading, host(for: target)?.canReadHistory == true {
                conversations[target, default: .init()].requiresResync = true
                await finishLoad(target, owner: beginLoad(target), rereadAfterChange: true)
                return
            }
            conversations[target, default: .init()].isLoading = false
            conversations[target, default: .init()].error = error.localizedDescription
            conversations[target, default: .init()].requiresResync = true
        }
    }

    private func setCapabilities(_ capabilities: CompanionCapabilities, for target: CompanionTarget) {
        guard let host = hosts.firstIndex(where: { $0.id == target.hostID }) else { return }
        if hosts[host].dispatcher?.agent?.id == target { hosts[host].dispatcher?.agent?.capabilities = capabilities; return }
        guard let project = hosts[host].projects.firstIndex(where: { $0.id == target.projectID }),
              let agent = hosts[host].projects[project].agents.firstIndex(where: { $0.id == target }) else { return }
        hosts[host].projects[project].agents[agent].capabilities = capabilities
    }

    func sendDraft(to target: CompanionTarget, wakeChoice: CompanionWakeChoice? = nil) async {
        let draft = drafts[target] ?? ""
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = attachmentDrafts[target] ?? []
        guard !text.isEmpty || !attachments.isEmpty, canSend(target) else { return }
        guard attachments.isEmpty || attachmentLimits(for: target) != nil else {
            notices[.operation(target)] = CompanionAttachmentError.imagesNotSupported.localizedDescription
            return
        }
        let commandID = UUID().uuidString
        let message = CompanionMessage(id: "local-\(commandID)", role: .user, text: text,
                                       timestamp: Date(), delivery: .sending, clientCommandID: commandID,
                                       images: attachments.map { .init(id: $0.id, mimeType: $0.mimeType, width: $0.width, height: $0.height, local: $0.bytes) })
        conversations[target, default: .init()].items.append(.message(message))
        setDraft("", for: target)
        flushDrafts()
        attachmentDrafts[target] = nil
        let dispatcher = isDispatcher(target)
        let sleeping = agent(for: target).map { $0.capabilities.contains(.wake) && ($0.status == .sleeping || $0.status == .stopped) } == true
        let firstMessageChoice = wakeChoice ?? (sleeping ? self.firstMessageChoice(for: target) : nil)
        let outcome = await submit(message, to: target, wakeChoice: firstMessageChoice, removeOptimisticOnVoiceLock: true)
        if let refusal = outcome.refusal, outcome.isVoiceCallActive || dispatcher || sleeping || wakeChoice != nil {
            // A session can end or a voice call can start after the button was enabled, including while a send is in flight.
            // Keep newer typing; a definitive refusal restores the submitted draft for editing.
            if (drafts[target] ?? "").isEmpty { setDraft(draft, for: target) }
            flushDrafts()
            if !attachments.isEmpty {
                let current = attachmentDrafts[target] ?? []
                let restored = Set(attachments.map(\.id))
                attachmentDrafts[target] = attachments + current.filter { !restored.contains($0.id) }
            }
            notices[.operation(target)] = refusal
        }
    }

    /// Retry is only offered for a definite rejection. Unknown delivery requires reconciliation first.
    func retry(messageID: String, target: CompanionTarget) async {
        guard canSend(target), let item = conversation(for: target).items.first(where: { $0.id == "message:\(messageID)" }),
              case .message(var message) = item, case .failed = message.delivery else { return }
        // A definitive rejection is cached by both transport and desktop. A
        // deliberate retry is a new logical command; uncertain outcomes never
        // enter this path and retain their original identity for reconciliation.
        let wakeChoice = message.clientCommandID.flatMap { sendRequests.removeValue(forKey: $0)?.wakeChoice }
        message.clientCommandID = UUID().uuidString
        message.delivery = .sending
        upsert(.message(message), target: target)
        let outcome = await submit(message, to: target, wakeChoice: wakeChoice, removeOptimisticOnVoiceLock: false)
        if outcome.isVoiceCallActive, let refusal = outcome.refusal {
            notices[.operation(target)] = refusal
        }
    }

    private func removeLocalMessage(id: String, commandID: String, target: CompanionTarget) {
        guard var items = conversations[target]?.items else { return }
        items.removeAll { item in
            guard case .message(let msg) = item else { return false }
            return msg.id == id && msg.clientCommandID == commandID
        }
        conversations[target]?.items = items
    }

    /// A definite refusal can restore a draft. Unknown delivery must first be reconciled.
    private func submit(_ message: CompanionMessage, to target: CompanionTarget, wakeChoice: CompanionWakeChoice? = nil,
                        removeOptimisticOnVoiceLock: Bool = false) async -> (refusal: String?, isVoiceCallActive: Bool) {
        guard var commandID = message.clientCommandID else { return (nil, false) }
        guard !isShutDown else { return (nil, false) }
        guard let commandOwner = reserveCommand(target) else {
            let detail = "Another command is already in progress. Try again when it finishes."
            updateDelivery(commandID, target: target, delivery: .failed(detail))
            return (detail, false)
        }
        notices[.operation(target)] = nil
        updateDelivery(commandID, target: target, delivery: .sending)
        defer { releaseCommand(target, owner: commandOwner) }
        do {
            var request = sendRequests[commandID] ?? CompanionSendRequest(target: target, text: message.text, clientCommandID: commandID,
                                                                          isSteering: agent(for: target)?.status == .working && agent(for: target)?.capabilities.contains(.steer) == true,
                                                                          queueIfBusy: agent(for: target)?.status == .working && agent(for: target)?.capabilities.contains(.steer) != true,
                                                                          wakeChoice: wakeChoice)
            // Every image goes up first; then one send names them all.
            if !message.images.isEmpty && request.attachmentIDs.isEmpty {
                request.attachmentIDs = try await upload(message.images, commandID: commandID, target: target, owner: commandOwner)
                guard ownsCommand(target, owner: commandOwner) else { return (nil, false) }
                updateDelivery(commandID, target: target, delivery: .sending)
            }
            sendRequests[commandID] = request
            do { _ = try await service.send(request) }
            catch CompanionAttachmentError.attachmentUnavailable where !message.images.isEmpty {
                guard ownsCommand(target, owner: commandOwner) else { return (nil, false) }
                // The ids expired or the desktop restarted. The old command id is fingerprinted with the old ids,
                // so upload again and send as a new command.
                for image in message.images { uploadedAttachmentIDs.removeValue(forKey: image.id) }
                sendRequests.removeValue(forKey: commandID)
                let renewed = UUID().uuidString
                renameCommand(commandID, to: renewed, target: target)
                commandID = renewed
                request.clientCommandID = renewed
                request.attachmentIDs = try await upload(message.images, commandID: renewed, target: target, owner: commandOwner)
                guard ownsCommand(target, owner: commandOwner) else { return (nil, false) }
                updateDelivery(renewed, target: target, delivery: .sending)
                sendRequests[renewed] = request
                _ = try await service.send(request)
            }
            guard ownsCommand(target, owner: commandOwner) else { return (nil, false) }
            updateDelivery(commandID, target: target, delivery: .accepted)
        } catch let error as CompanionAttachmentError {
            guard ownsCommand(target, owner: commandOwner) else { return (nil, false) }
            if error == .imagesNotSupported { imagesRefused[target] = conversation(for: target).sessionID ?? "" }
            updateDelivery(commandID, target: target, delivery: .failed(error.localizedDescription))
            return (error.localizedDescription, false)
        } catch let error as CompanionServiceError {
            guard ownsCommand(target, owner: commandOwner) else { return (nil, false) }
            if case .uncertain(let detail) = error {
                updateDelivery(commandID, target: target, delivery: .uncertain(detail))
            } else if case .voiceCallActive(let detail) = error {
                if removeOptimisticOnVoiceLock, message.id.hasPrefix("local-") {
                    sendRequests.removeValue(forKey: commandID)
                    removeLocalMessage(id: message.id, commandID: commandID, target: target)
                } else {
                    updateDelivery(commandID, target: target, delivery: .failed(detail))
                }
                return (detail, true)
            } else {
                if case .wrongMachine = error { fail(error, for: target) }
                updateDelivery(commandID, target: target, delivery: .failed(error.localizedDescription))
                return (error.localizedDescription, false)
            }
        } catch {
            guard ownsCommand(target, owner: commandOwner) else { return (nil, false) }
            updateDelivery(commandID, target: target, delivery: .uncertain(error.localizedDescription))
        }
        return (nil, false)
    }

    /// Uploads in order, reusing ids from an earlier try. Waits out a short `Retry-After` up to twice.
    private func upload(_ images: [CompanionMessageImage], commandID: String, target: CompanionTarget, owner: UUID) async throws -> [String] {
        var ids: [String] = []
        for (index, image) in images.enumerated() {
            guard ownsCommand(target, owner: owner) else { throw CancellationError() }
            updateDelivery(commandID, target: target, delivery: .uploading(completed: index, total: images.count))
            if let id = uploadedAttachmentIDs[image.id] { ids.append(id); continue }
            guard let bytes = image.local, let mimeType = image.mimeType else {
                throw CompanionServiceError.rejected("This image is no longer on your device. Pick it again.")
            }
            let attachment = CompanionImageAttachment(id: image.id, bytes: bytes, mimeType: mimeType, width: image.width ?? 0, height: image.height ?? 0)
            var waits = 0
            while true {
                guard ownsCommand(target, owner: owner) else { throw CancellationError() }
                do {
                    let id = try await service.upload(attachment, target: target)
                    guard ownsCommand(target, owner: owner) else { throw CancellationError() }
                    uploadedAttachmentIDs[image.id] = id
                    ids.append(id)
                    break
                } catch CompanionAttachmentError.rateLimited(let seconds) where waits < 2 && (seconds ?? 5) <= 30 {
                    guard ownsCommand(target, owner: owner) else { throw CancellationError() }
                    waits += 1
                    try await clock.sleep(.seconds(max(1, seconds ?? 5)))
                }
            }
        }
        return ids
    }

    private func renameCommand(_ old: String, to new: String, target: CompanionTarget) {
        var items = conversation(for: target).items
        for index in items.indices {
            if case .message(var message) = items[index], message.clientCommandID == old {
                message.clientCommandID = new
                items[index] = .message(message)
            }
        }
        conversations[target, default: .init()].items = items
    }

    func canSleep(_ target: CompanionTarget) -> Bool {
        return canOperate(target) && !pendingCommands.contains(target) && hostMetadata(for: target)?.canControl == true
            && agent(for: target).map { !$0.isQuick && $0.isSleepingOnDesktop == false } == true
    }
    func sleepAgent(_ target: CompanionTarget) async {
        guard canSleep(target), let commandOwner = reserveCommand(target) else { return }
        sleepRequests.insert(target)
        retiredSleepConfirmations.remove(target)
        notices[.operation(target)] = nil
        defer { releaseCommand(target, owner: commandOwner) }
        do {
            if host(for: target)?.providerApplyV2?.isSupported == true {
                let id = UUID().uuidString
                confirmedSleepCommands[target] = id
                try await service.sleepAndWait(target, clientCommandID: id)
                guard ownsCommand(target, owner: commandOwner) else { return }
                confirmedSleepCommands[target] = nil; sleepRequests.remove(target)
            } else {
                try await service.sleepAgent(target, clientCommandID: UUID().uuidString)
            }
            guard ownsCommand(target, owner: commandOwner) else { return }
            await refreshSleepState(target)
        } catch {
            guard ownsCommand(target, owner: commandOwner) else { return }
            // A lost reply is not a refusal and must not unlock provider changes or a new start.
            if case CompanionServiceError.rejected = error { sleepRequests.remove(target); confirmedSleepCommands[target] = nil }
            if case CompanionServiceError.unavailable = error { sleepRequests.remove(target); confirmedSleepCommands[target] = nil }
            fail(error, for: target)
        }
    }
    func refreshSleepState(_ target: CompanionTarget) async {
        guard !sleepRefreshes.contains(target), host(for: target)?.connection.canOperate == true else { return }
        sleepRefreshes.insert(target)
        defer { sleepRefreshes.remove(target) }
        if let id = confirmedSleepCommands[target] {
            do {
                try await service.sleepAndWait(target, clientCommandID: id)
                confirmedSleepCommands[target] = nil; sleepRequests.remove(target); notices[.operation(target)] = nil
            }
            catch is CompanionSleepConfirmationExpired {
                confirmedSleepCommands[target] = nil
                retiredSleepConfirmations.insert(target)
                // A fresh, connected catalog must resolve whether Sleep actually happened.
                do { try await service.refreshSleepState(target) }
                catch { fail(error, for: target) }
                return
            }
            catch {
                // Only this command's definite refusal can retire its pending stop.
                if case CompanionServiceError.rejected = error { sleepRequests.remove(target); confirmedSleepCommands[target] = nil }
                if case CompanionServiceError.unavailable = error { sleepRequests.remove(target); confirmedSleepCommands[target] = nil }
                fail(error, for: target)
                return
            }
        }
        do { try await service.refreshSleepState(target) }
        // A failed catalog read says nothing about whether an acknowledged stop completed.
        catch { fail(error, for: target) }
    }

    func cancel(_ target: CompanionTarget) async {
        guard canOperate(target), !pendingCommands.contains(target), agent(for: target)?.capabilities.contains(.cancel) == true else { return }
        guard let commandOwner = reserveCommand(target) else { return }
        notices[.operation(target)] = nil
        defer { releaseCommand(target, owner: commandOwner) }
        do { try await service.cancel(target, clientCommandID: UUID().uuidString) }
        catch {
            guard ownsCommand(target, owner: commandOwner) else { return }
            fail(error, for: target)
        }
    }

    // A value-only witness shared by queued presentations and every direct/raw answer.
    // Retain the last attempt while this chat exists: even a refused answer supersedes old intent.
    private var approvalAttempts: [CompanionTarget: [String: UUID]] = [:]
    private var approvalResponseOwners: [CompanionTarget: UUID] = [:]
    // Lifetime tombstones: unlike request records, these are never cleared or reset.
    // Checked increment refuses overflow instead of ever reusing a captured scope.
    private var approvalScopeGenerations: [CompanionTarget: UInt64] = [:]
    func approvalScopeGeneration(for target: CompanionTarget) -> UInt64 {
        approvalScopeGenerations[target] ?? 0
    }
    // Per-host lifetime counter, bumped whenever a host that could operate stops being able to.
    // Never cleared. Kept apart from scope generations, which would fence an in-flight answer's own completion.
    private var approvalConnectionGenerations: [String: UInt64] = [:]
    func approvalConnectionGeneration(hostID: String) -> UInt64 {
        approvalConnectionGenerations[hostID] ?? 0
    }
    /// Refuses a captured answer whose host has lost its connection since capture, without a retry.
    /// The reconnecting check runs first so an answer during reconnecting keeps that notice.
    func approvalConnectionRefusal(_ presentation: CompanionDecisionPresentation, approval: CompanionApproval,
                                   option: CompanionApprovalOption) -> CompanionDecisionResponseOutcome? {
        guard !isShutDown else { return .notSent(.shutDown) }
        let target = presentation.target
        let label = "\(option.label) for \(agent(for: target)?.displayName ?? target.agentID)"
        let action = CompanionDecisionNotice.Action.approval(approval.id)
        if blockDecisionWhileReconnecting(action, hostID: target.hostID, target: target, label: label) { return .notSent(.reconnecting) }
        guard presentation.connectionGeneration == approvalConnectionGeneration(hostID: target.hostID) else {
            recordDecisionNotice(action, hostID: target.hostID, target: target, label: label,
                                 detail: CompanionDecisionResponseOutcome.NotSentReason.reconnecting.detail, cause: .reconnecting)
            return .notSent(.reconnecting)
        }
        return nil
    }
    func approvalAttemptID(_ decisionID: String, target: CompanionTarget) -> UUID? {
        approvalAttempts[target]?[decisionID]
    }

    @discardableResult
    func respond(_ approval: CompanionApproval, option: CompanionApprovalOption, target: CompanionTarget) async -> CompanionDecisionResponseOutcome {
        guard !isShutDown else { return .notSent(.shutDown) }
        guard conversation(for: target).items.contains(.approval(approval)),
              approval.eventReference.map({ $0.sessionID == conversation(for: target).sessionID }) ?? true else {
            if approvalAlreadyHandled(approval, target: target) { return .notSent(.alreadyHandled) }
            return approvalResponseNotSent(.requestChanged, approval: approval, option: option, target: target)
        }
        let action = CompanionDecisionNotice.Action.approval(approval.id)
        if blockDecisionWhileReconnecting(action, hostID: target.hostID, target: target,
                                          label: "\(option.label) for \(agent(for: target)?.displayName ?? target.agentID)") { return .notSent(.reconnecting) }
        guard agent(for: target)?.capabilities.contains(.approve) == true,
              approval.resolution == .pending, approval.options.contains(option),
              option.isAnswerable(persistentApprovals: canAnswerPersistentApprovals(target)) else {
            return approvalResponseNotSent(.unavailable, approval: approval, option: option, target: target)
        }
        if conversationChrome(for: target).isLoading {
            return approvalResponseNotSent(.loadingHistory, approval: approval, option: option, target: target)
        }
        if conversationChrome(for: target).requiresResync {
            return approvalResponseNotSent(.needsResync, approval: approval, option: option, target: target)
        }
        if pendingCommands.contains(target) {
            return approvalResponseNotSent(.commandInFlight, approval: approval, option: option, target: target)
        }
        guard canOperate(target) else {
            return approvalResponseNotSent(.unavailable, approval: approval, option: option, target: target)
        }
        guard !option.allows || canApprove(approval, target: target) else {
            return approvalResponseNotSent(.reviewRequired, approval: approval, option: option, target: target)
        }
        let attemptID = UUID()
        guard reserveCommand(target, owner: attemptID) != nil else {
            return approvalResponseNotSent(.commandInFlight, approval: approval, option: option, target: target)
        }
        approvalAttempts[target, default: [:]]["approval:\(approval.id)"] = attemptID
        dismissDecisionNotice(hostID: target.hostID, action: action, target: target)
        var submitted = approval
        submitted.resolution = .submitting
        upsert(.approval(submitted), target: target)
        let owner = decisionPresentation(.approval(submitted), target: target)
        approvalResponseOwners[target] = attemptID
        notices[.operation(target)] = nil
        defer {
            if approvalResponseOwners[target] == attemptID {
                approvalResponseOwners[target] = nil
            }
            releaseCommand(target, owner: attemptID)
        }
        do {
            try await service.respond(to: approval.id, optionID: option.id, reviewedDigest: option.allows && fullReviews[target]?[approval.id]?.reference == approval.eventReference ? fullReviews[target]?[approval.id]?.digest : nil, target: target, clientCommandID: UUID().uuidString)
            guard ownsApprovalResponse(owner) else { return .attempted }
            submitted.resolution = option.allows ? .allowed : .denied
            upsert(.approval(submitted), target: target)
        } catch {
            guard ownsApprovalResponse(owner) else { return .attempted }
            fullReviews[target]?[approval.id] = nil
            if option.allows, case CompanionServiceError.incompleteRepresentation = error {
                notices[.fullReview(target, approvalID: approval.id)] = "Review the full request before allowing it, or review it on the computer."
            }
            if case CompanionServiceError.rejected = error {
                upsert(.approval(approval), target: target)
            } else if case CompanionServiceError.incompleteRepresentation = error {
                upsert(.approval(approval), target: target)
            } else {
                submitted.resolution = .uncertain
                upsert(.approval(submitted), target: target)
                conversations[target, default: .init()].requiresResync = true
            }
            fail(error, for: target)
        }
        return .attempted
    }

    /// Every refused preflight has a visible explanation; shutdown must not resurrect cleared store state.
    func approvalResponseNotSent(_ reason: CompanionDecisionResponseOutcome.NotSentReason, approval: CompanionApproval,
                                option: CompanionApprovalOption, target: CompanionTarget) -> CompanionDecisionResponseOutcome {
        guard !isShutDown else { return .notSent(.shutDown) }
        recordDecisionNotice(.approval(approval.id), hostID: target.hostID, target: target,
                             label: "\(option.label) for \(agent(for: target)?.displayName ?? target.agentID)",
                             detail: reason.detail, cause: .precondition)
        return .notSent(reason)
    }

    func canApprove(_ approval: CompanionApproval, target: CompanionTarget) -> Bool {
        guard canOperate(target), approval.resolution == .pending else { return false }
        let decisions = conversationDecisions(for: target)
        if let reference = approval.eventReference {
            guard let current = decisions.approvalsByID[approval.id],
                  current.resolution == .pending,
                  current.eventReference == reference,
                  decisions.sessionID == reference.sessionID else { return false }
        }
        guard notices[.fullReview(target, approvalID: approval.id)] == nil else { return false }
        guard approval.isIncomplete else { return true }
        // A full review is bound to the request's session and sequence; without them there is nothing to review here (#512).
        guard let reference = approval.eventReference else { return false }
        return fullReviews[target]?[approval.id]?.reference == reference
            && decisions.sessionID == reference.sessionID
    }
    private func clearFullReviews(_ target: CompanionTarget) {
        fullReviews[target] = nil; fetchedReviews[target] = nil; removeFullReviewNotices { $0 == target }
    }
    func fullReviewReason(_ approval: CompanionApproval, target: CompanionTarget) -> String? {
        guard approval.resolution == .pending else { return nil }
        if !canOperate(target) { return "Reconnect and refresh this conversation before answering the request." }
        if canApprove(approval, target: target) { return nil }
        return notices[.fullReview(target, approvalID: approval.id)] ?? notices[.fullReviewFetch(target, approvalID: approval.id)] ?? "Incomplete request. Review the full request before allowing it, or deny it here."
    }
    func fetchFullEvent(_ reference: CompanionEventReference, target: CompanionTarget) async throws -> AnnexFullEvent {
        guard canOperate(target) else { throw CompanionServiceError.rejected("Reconnect to the computer, then review this event again.") }
        let id = reference.event["type"]?.string == "permission_request" ? reference.event["data"]?["requestId"]?.string : nil
        if let id { fullReviews[target]?[id] = nil; fetchedReviews[target]?[id] = nil }
        do {
            let full = try await service.fullEvent(reference, target: target)
            guard canOperate(target) else { throw CompanionServiceError.rejected("Reconnect to the computer, then review this event again.") }
            if let id { fetchedReviews[target, default: [:]][id] = .init(reference: reference, digest: full.digest) }
            return full
        } catch {
            if let id { notices[.fullReviewFetch(target, approvalID: id)] = CompanionFullReview.reason(error) }
            throw error
        }
    }
    @discardableResult func acknowledgeFullReview(_ full: AnnexFullEvent, reference: CompanionEventReference, target: CompanionTarget) -> Bool {
        let decisions = conversationDecisions(for: target)
        guard canOperate(target), full.agentID == target.agentID, full.sessionID == reference.sessionID, full.sequence == reference.sequence,
              let id = full.event["data"]?["requestId"]?.string,
              fetchedReviews[target]?[id]?.digest == full.digest, fetchedReviews[target]?[id]?.reference == reference,
              let pending = decisions.approvalsByID[id],
              pending.resolution == .pending, pending.eventReference == reference,
              decisions.sessionID == reference.sessionID else { return false }
        fullReviews[target, default: [:]][id] = .init(reference: reference, digest: full.digest)
        notices[.fullReview(target, approvalID: id)] = nil
        notices[.fullReviewFetch(target, approvalID: id)] = nil
        return true
    }

    /// Whether "Allow always" and other lasting answers can be sent from here.
    func canAnswerPersistentApprovals(_ target: CompanionTarget) -> Bool { hostMetadata(for: target)?.canControl == true }

    // MARK: Model, effort and permission level (#155)

    /// The composer's controls can send now: live, connected, and no other command in flight.
    func canChangeChatControls(_ target: CompanionTarget) -> Bool {
        canOperate(target) && !pendingCommands.contains(target) && agent(for: target)?.chatControls != nil
    }
    func setModel(_ model: String, effort: CompanionEffortChoice?, target: CompanionTarget) async {
        guard canChangeChatControls(target), let controls = agent(for: target)?.chatControls else { return }
        let switching = model != controls.model
        // The Dispatcher owns models/effort through Behavior. A model switch may
        // still be offered by its CLI, but must never pin a provider effort.
        let dispatcher = isDispatcher(target)
        guard !dispatcher || switching else { return }
        let effort = dispatcher ? nil : effort
        guard switching ? controls.showsModelMenu && controls.models.contains(where: { $0.id == model }) : effort != nil && controls.showsEffortMenu,
              effort != .providerDefault || controls.effortDefault else { return }
        await runChatControl(target) { try await service.setModel(model, effort: effort, target: target, clientCommandID: $0) }
    }
    func setLevel(_ level: CompanionPermissionLevel, target: CompanionTarget) async {
        guard canChangeChatControls(target), let controls = agent(for: target)?.chatControls,
              level != controls.currentLevel, controls.liveLevels.contains(level) else { return }
        await runChatControl(target) { try await service.setLevel(level, target: target, clientCommandID: $0) }
    }
    /// The change shows when the session's own event arrives. A refusal means the phone's view was stale, so read it again.
    private func runChatControl(_ target: CompanionTarget, _ command: (String) async throws -> Void) async {
        guard let commandOwner = reserveCommand(target) else { return }
        notices[.operation(target)] = nil
        defer { releaseCommand(target, owner: commandOwner) }
        do { try await command(UUID().uuidString) }
        catch {
            guard ownsCommand(target, owner: commandOwner) else { return }
            fail(error, for: target)
            if case CompanionServiceError.uncertain = error { conversations[target, default: .init()].requiresResync = true }
            else if case CompanionServiceError.rejected = error { await load(target, force: true) }
        }
    }

    func canAnswer(_ request: CompanionHelperRequest) -> Bool {
        guard !isShutDown, let host = hosts.first(where: { $0.id == request.hostID }),
              let listed = host.helperRequests.first(where: { $0.id == request.id }) else { return false }
        // A retained confirmation can outlive its card: neither its copy nor the listed one may have expired (#1280).
        let now = clock.now()
        return host.connection.canOperate && host.canControl && !helperRequestsInFlight.contains(request.slot)
            && !consumedHelperRequests.contains(request.requestKey) && !request.isExpired(at: now) && !listed.isExpired(at: now)
    }

    func canApprove(_ request: CompanionHelperRequest) -> Bool {
        canAnswer(request) && request.canApprove

    }

    /// Approve or decline a helper request, as the desktop's Needs you does. Approving a dispose with work at risk is
    /// the desktop's "Dispose anyway"; one whose checks couldn't run can only be declined.
    func answer(_ request: CompanionHelperRequest, approve: Bool) async {
        guard !isShutDown else { return }
        let action = CompanionDecisionNotice.Action.helper(request.id)
        if blockDecisionWhileReconnecting(action, hostID: request.hostID, target: request.agentTarget,
                                          label: "\(approve ? request.approveLabel : "Decline") for \(request.helperName)") { return }
        guard canAnswer(request), !approve || canApprove(request) else { return }
        let listed = hosts.first(where: { $0.id == request.hostID })?.helperRequests.first(where: { $0.id == request.id })
        dismissDecisionNotice(hostID: request.hostID, action: action, target: request.agentTarget)
        let force = approve && request.kind == .dispose && request.dispose?.workAtRisk == true
        helperRequestsInFlight.insert(request.slot)
        notices[.helperAnswer(slot: request.slot)] = nil
        defer { helperRequestsInFlight.remove(request.slot) }
        do {
            try await service.answerHelperRequest(request, approve: approve, force: force, clientCommandID: UUID().uuidString)
            // The desktop's next snapshot drops it too; mark this request instance consumed and drop it now
            // so a stale buffered host report cannot make it answerable again (#1237).
            consumedHelperRequests.record(request, listed: listed, at: clock.now())
            if let index = hosts.firstIndex(where: { $0.id == request.hostID }) {
                hosts[index].helperRequests.removeAll { $0.id == request.id }
            }
        } catch let error as CompanionHelperRequestConsumed {
            consumedHelperRequests.record(request, listed: listed, at: clock.now())
            notices[.helperRequestRefused] = error.message
            if let index = hosts.firstIndex(where: { $0.id == request.hostID }) { hosts[index].helperRequests.removeAll { $0.id == request.id } }
        } catch {
            notices[.helperAnswer(slot: request.slot)] = error.localizedDescription
        }
    }

    func canAnswer(_ request: CompanionGrantRequest) -> Bool {
        guard !isShutDown, let host = hosts.first(where: { $0.id == request.hostID }) else { return false }
        return host.connection.canOperate && host.canControl && !grantRequestsInFlight.contains(request.slot)
            && request.controlEpoch == host.controlEpoch
            && (!request.isAppUpdate || request.update != nil)
            && host.grantRequests.contains { $0.id == request.id && $0.controlEpoch == host.controlEpoch } && !request.isExpired(at: clock.now())
    }

    /// Answer a Clubhouse grant request, as the desktop's Needs you does. Only an answer the request lists is sent.
    func answer(_ request: CompanionGrantRequest, with answer: CompanionGrantRequest.Answer, updateMode: AnnexUpdateMode? = nil) async {
        guard !isShutDown else { return }
        let action = CompanionDecisionNotice.Action.grant(request.id, epoch: request.controlEpoch)
        let label = updateMode.map { $0 == .now ? "Restart now" : "When idle" } ?? answer.label
        if blockDecisionWhileReconnecting(action, hostID: request.hostID, target: request.agentTarget,
                                          label: "\(label) for \(request.agentName)") { return }
        guard canAnswer(request), request.answers.contains(answer) else { return }
        guard (request.isAppUpdate && answer == .allowOnce) == (updateMode != nil) else {
            notices[.grantAnswer(slot: request.slot)] = "Choose Restart now or When idle before allowing an update."
            return
        }
        let review = Self.review(of: request, for: answer)
        guard !answer.allows || review.canAllow else {
            notices[.grantAnswer(slot: request.slot)] = CompanionGrantRequestError.reviewUnavailableMessage
            return
        }
        dismissDecisionNotice(hostID: request.hostID, action: action, target: request.agentTarget)
        // A retry repeats the saved command, so a changed review needs a new one.
        let attempt = grantAnswerAttempts[request.slot].flatMap {
            $0.answer == answer && $0.mode == updateMode && $0.digest == review.digest ? $0.commandID : nil
        } ?? UUID().uuidString
        grantAnswerAttempts[request.slot] = (answer, updateMode, review.digest, attempt)
        grantRequestsInFlight.insert(request.slot)
        notices[.grantAnswer(slot: request.slot)] = nil
        defer { grantRequestsInFlight.remove(request.slot) }
        do {
            try await service.answerGrantRequest(request, answer: answer, updateMode: updateMode, clientCommandID: attempt)
            guard grantAnswerAttempts[request.slot]?.commandID == attempt else { return }
            grantAnswerAttempts[request.slot] = nil
            removeGrantRequest(request)
        } catch CompanionGrantRequestError.gone(let message) {
            guard grantAnswerAttempts[request.slot]?.commandID == attempt else { return }
            grantAnswerAttempts[request.slot] = nil
            notices[.grantRequestGone] = message
            removeGrantRequest(request)
        } catch let error as CompanionServiceError {
            guard grantAnswerAttempts[request.slot]?.commandID == attempt else { return }
            // Only a lost reply keeps the command id: the same answer again replays the desktop's receipt.
            if case .uncertain = error {} else { grantAnswerAttempts[request.slot] = nil }
            notices[.grantAnswer(slot: request.slot)] = error.localizedDescription
        } catch {
            guard grantAnswerAttempts[request.slot]?.commandID == attempt else { return }
            grantAnswerAttempts[request.slot] = nil
            notices[.grantAnswer(slot: request.slot)] = error.localizedDescription
        }
    }
    private static func review(of request: CompanionGrantRequest, for answer: CompanionGrantRequest.Answer) -> (canAllow: Bool, digest: String?) {
        #if canImport(Darwin)
        return (request.canAllowGrant, request.digestToSend(for: answer))
        #else
        // CompanionGrantReview.swift isn't in the Linux scope: without it, nothing that needs a review can be allowed.
        let reviews = [request.deleteReview, request.remoteCreateReview, request.browserEvaluateReview, request.grantChangeReview,
                       request.importReview, request.agentReview, request.fileOfferOutcome]
        return (!request.reviewUnavailable && request.originMachine == nil && reviews.allSatisfy { $0 == nil }, nil)
        #endif
    }
    private func removeGrantRequest(_ request: CompanionGrantRequest) {
        if let index = hosts.firstIndex(where: { $0.id == request.hostID }) { hosts[index].grantRequests.removeAll { $0.id == request.id } }
    }

    func canAnswer(_ permission: CompanionDispatcherHelperPermission) -> Bool {
        guard !isShutDown, let host = hosts.first(where: { $0.id == permission.hostID }) else { return false }
        return host.connection.canOperate && !dispatcherHelperPermissionsInFlight.contains(permission.slot)
            && host.dispatcherHelperPermissions.contains { $0.slot == permission.slot }
    }

    /// Allow or deny a Dispatcher helper's permission request. A cut request is deny-only (#512); one the desktop no
    /// longer has drops, as a gone grant request does.
    func answer(_ permission: CompanionDispatcherHelperPermission, allow: Bool) async {
        guard !isShutDown else { return }
        let action = CompanionDecisionNotice.Action.helper(permission.slot)
        let label = allow ? permission.allowLabel : permission.denyLabel
        if blockDecisionWhileReconnecting(action, hostID: permission.hostID, label: "\(label) for \(permission.label)") { return }
        guard canAnswer(permission), !allow || permission.canAllow else { return }
        dismissDecisionNotice(hostID: permission.hostID, action: action)
        dispatcherHelperPermissionsInFlight.insert(permission.slot)
        notices[.helperAnswer(slot: permission.slot)] = nil
        defer { dispatcherHelperPermissionsInFlight.remove(permission.slot) }
        do {
            try await service.answerDispatcherHelperPermission(permission, allow: allow)
            removeDispatcherHelperPermission(permission)
        } catch CompanionGrantRequestError.gone(let message) {
            notices[.grantRequestGone] = message
            removeDispatcherHelperPermission(permission)
        } catch {
            notices[.helperAnswer(slot: permission.slot)] = error.localizedDescription
        }
    }
    private func removeDispatcherHelperPermission(_ permission: CompanionDispatcherHelperPermission) {
        if let index = hosts.firstIndex(where: { $0.id == permission.hostID }) {
            hosts[index].dispatcherHelperPermissions.removeAll { $0.slot == permission.slot }
        }
    }

    func isAlreadyCheckingAppUpdate(hostID: String) -> Bool {
        appUpdateChecksAlreadyRunning[hostID] != nil
    }
    func checkAppUpdate(hostID: String) async {
        guard !isShutDown else { return }
        guard let host = hosts.first(where: { $0.id == hostID }), host.canControl else {
            notices[.appUpdateCheck(hostID: hostID)] = "This computer cannot check for updates from your device."
            return
        }
        guard host.connection.canOperate else {
            notices[.appUpdateCheck(hostID: hostID)] = "Checking was blocked while reconnecting. Check again after the computer reconnects."
            return
        }
        guard !appUpdateChecksInFlight.contains(hostID), !isAlreadyCheckingAppUpdate(hostID: hostID) else {
            notices[.appUpdateCheck(hostID: hostID)] = "Already checking."
            return
        }
        let attempt = appUpdateCheckAttempts[hostID] ?? (epoch: host.controlEpoch, commandID: UUID().uuidString)
        appUpdateCheckAttempts[hostID] = attempt
        appUpdateChecksInFlight.insert(hostID)
        notices[.appUpdateCheck(hostID: hostID)] = nil
        defer { appUpdateChecksInFlight.remove(hostID) }
        do {
            try await service.checkAppUpdate(hostID: hostID, clientCommandID: attempt.commandID)
            if appUpdateCheckAttempts[hostID]?.commandID == attempt.commandID {
                appUpdateCheckAttempts[hostID] = nil
            }
        } catch {
            guard appUpdateCheckAttempts[hostID]?.commandID == attempt.commandID,
                  let current = hosts.first(where: { $0.id == hostID }), current.controlEpoch == attempt.epoch else { return }
            if error is CompanionAppUpdateCheckRunning {
                appUpdateChecksAlreadyRunning[hostID] = current.appUpdateRevision
            }
            switch error {
            case CompanionServiceError.uncertain: break
            default: appUpdateCheckAttempts[hostID] = nil
            }
            notices[.appUpdateCheck(hostID: hostID)] = error.localizedDescription
        }
    }
    func requestAppUpdate(hostID: String) async {
        let action = CompanionDecisionNotice.Action.requestUpdate
        guard let host = appUpdateHost(hostID: hostID, action: action) else { return }
        guard host.appUpdate?.canRequest == true else {
            recordUpdateDecisionNotice(action, hostID: hostID, detail: "needs refreshed update status before trying again.")
            return
        }
        dismissDecisionNotice(hostID: hostID, action: action)
        await changeAppUpdate(host, requestID: nil)
    }
    func cancelAppUpdate(hostID: String) async {
        let action = CompanionDecisionNotice.Action.cancelUpdate(hosts.first { $0.id == hostID }?.appUpdate?.request?.requestId)
        guard let host = appUpdateHost(hostID: hostID, action: action) else { return }
        guard let request = host.appUpdate?.request, request.canCancel else {
            recordUpdateDecisionNotice(action, hostID: hostID, detail: "can no longer be cancelled. Refresh its status.")
            return
        }
        dismissDecisionNotice(hostID: hostID, action: action)
        await changeAppUpdate(host, requestID: request.requestId)
    }
    var attentionDecisionNotices: [CompanionDecisionNotice] {
        hosts.flatMap { notices.decisions(hostID: $0.id) }
    }
    func decisionNotices(for target: CompanionTarget) -> [CompanionDecisionNotice] {
        notices.decisions(hostID: target.hostID).filter { $0.target == target }
    }
    func decisionNotices(for request: CompanionGrantRequest) -> [CompanionDecisionNotice] {
        decisionNotices(for: request.agentTarget).filter { $0.action == .grant(request.id, epoch: request.controlEpoch) }
    }
    /// The "Not sent" notices of one computer, oldest first.
    func decisionNotices(hostID: String) -> [CompanionDecisionNotice] { notices.decisions(hostID: hostID) }
    /// Takes a notice down: the person dismissed it, or the place that showed it closed.
    func dismissNotice(_ key: CompanionNotice.Key) { notices[key] = nil }
    /// A mounted screen claims, or gives up, presenting the shared alert for `key`.
    func claimNoticeAlert(_ key: CompanionNotice.Key, _ id: UUID) {
        var owners = noticeAlertOwners[key] ?? CompanionNoticeOwners()
        owners.claim(id)
        noticeAlertOwners[key] = owners
    }
    func releaseNoticeAlert(_ key: CompanionNotice.Key, _ id: UUID) {
        guard var owners = noticeAlertOwners[key] else { return }
        owners.release(id)
        noticeAlertOwners[key] = owners.current == nil ? nil : owners
    }
    func dismissDecisionNotice(_ notice: CompanionDecisionNotice) {
        dismissDecisionNotice(hostID: notice.hostID, action: notice.action, target: notice.target)
    }
    private func dismissDecisionNotice(hostID: String, action: CompanionDecisionNotice.Action, target: CompanionTarget? = nil) {
        notices[.notSent(CompanionDecisionNotice.ID(hostID: hostID, target: target, action: action))] = nil
    }
    private func recordDecisionNotice(_ action: CompanionDecisionNotice.Action, hostID: String, target: CompanionTarget? = nil,
                                      label: String, detail: String = "was blocked while reconnecting. Answer again.",
                                      cause: CompanionDecisionNotice.Cause = .reconnecting) {
        let notice = CompanionDecisionNotice(hostID: hostID, target: target, action: action, cause: cause,
            epoch: hosts.first { $0.id == hostID }?.controlEpoch, sessionID: target.flatMap { conversations[$0]?.sessionID },
            label: label, detail: detail)
        dismissDecisionNotice(notice)
        notices.set(CompanionNotice(notice), for: .notSent(notice.id))
    }
    private func blockDecisionWhileReconnecting(_ action: CompanionDecisionNotice.Action, hostID: String,
                                                target: CompanionTarget? = nil, label: String) -> Bool {
        guard hosts.first(where: { $0.id == hostID })?.connection.canOperate != true else { return false }
        recordDecisionNotice(action, hostID: hostID, target: target, label: label)
        return true
    }
    private func recordUpdateDecisionNotice(_ action: CompanionDecisionNotice.Action, hostID: String, detail: String,
                                            cause: CompanionDecisionNotice.Cause = .precondition) {
        let hostName = hosts.first { $0.id == hostID }?.name ?? "computer"
        let label = action == .requestUpdate ? "Request update on \(hostName)" : "Cancel update request on \(hostName)"
        recordDecisionNotice(action, hostID: hostID, label: label, detail: detail, cause: cause)
    }
    private func appUpdateHost(hostID: String, action: CompanionDecisionNotice.Action) -> CompanionHost? {
        guard !isShutDown else { return nil }
        guard hosts.first(where: { $0.id == hostID })?.connection.canOperate == true else {
            recordUpdateDecisionNotice(action, hostID: hostID, detail: "was blocked while reconnecting. Answer again.", cause: .reconnecting)
            return nil
        }
        guard let host = hosts.first(where: { $0.id == hostID }), host.canControl else {
            recordUpdateDecisionNotice(action, hostID: hostID, detail: "is unavailable because this computer cannot apply updates from your device.")
            return nil
        }
        guard !appUpdateInFlight.contains(hostID) else {
            recordUpdateDecisionNotice(action, hostID: hostID, detail: "must wait for the update command already in progress.", cause: .updateInFlight)
            return nil
        }
        return host
    }
    private func changeAppUpdate(_ host: CompanionHost, requestID: String?) async {
        let hostID = host.id, epoch = host.controlEpoch
        let key = AppUpdateAttemptKey(hostID: hostID, epoch: epoch, requestID: requestID)
        let attempt = appUpdateAttempts[key] ?? .init(
            commandID: UUID().uuidString, previousRequestID: host.appUpdate?.request?.requestId, requestID: requestID,
            initialVersion: host.appUpdate?.currentVersion,
            targetVersion: requestID == nil ? host.appUpdate?.availableVersion : host.appUpdate?.request?.version)
        appUpdateAttempts[key] = attempt
        appUpdateInFlight.insert(hostID); notices[.appUpdate(hostID: hostID)] = nil
        defer {
            appUpdateInFlight.remove(hostID)
            notices.removeAll { _, notice in notice.decision.map { $0.hostID == hostID && $0.cause == .updateInFlight } ?? false }
        }
        do {
            if let requestID { try await service.cancelAppUpdate(hostID: hostID, requestID: requestID, clientCommandID: attempt.commandID) }
            else { try await service.requestAppUpdate(hostID: hostID, clientCommandID: attempt.commandID) }
            appUpdateAttempts[key] = nil
        } catch {
            guard appUpdateAttempts[key]?.commandID == attempt.commandID else { return }
            guard let host = hosts.first(where: { $0.id == hostID }), host.controlEpoch == epoch else {
                appUpdateAttempts[key] = nil
                return
            }
            if case CompanionServiceError.uncertain = error {
                guard appUpdateAttempts[key] != nil else { return }
            } else { appUpdateAttempts[key] = nil }
            notices[.appUpdate(hostID: hostID)] = error.localizedDescription
        }
    }
    private func reconcileAppUpdateAttempts(in incoming: [CompanionHost]) {
        guard !appUpdateAttempts.isEmpty else { return }
        var unresolved: [AppUpdateAttemptKey: AppUpdateAttempt] = [:]
        for (key, var attempt) in appUpdateAttempts {
            guard let host = incoming.first(where: { $0.id == key.hostID && $0.controlEpoch == key.epoch }) else { continue }
            if let update = host.appUpdate {
                if let initial = attempt.initialVersion, let target = attempt.targetVersion,
                   update.currentVersion == target, initial != target {
                    notices[.appUpdate(hostID: key.hostID)] = nil
                    continue
                }
                // A repeated terminal row from before this attempt does not identify its new request.
                if attempt.requestID == nil, let request = update.request, request.requestId != attempt.previousRequestID {
                    attempt.requestID = request.requestId
                }
                if let requestID = attempt.requestID,
                   update.request?.requestId != requestID || update.request?.isActive != true {
                    notices[.appUpdate(hostID: key.hostID)] = nil
                    continue
                }
            }
            unresolved[key] = attempt
        }
        if unresolved != appUpdateAttempts { appUpdateAttempts = unresolved }
    }

    func answer(_ question: CompanionQuestion, answers: [String: CompanionAnswer], target: CompanionTarget) async {
        guard !isShutDown, conversation(for: target).items.contains(.question(question)) else { return }
        let action = CompanionDecisionNotice.Action.question(question.id)
        if blockDecisionWhileReconnecting(action, hostID: target.hostID, target: target,
                                          label: "Answer for \(agent(for: target)?.displayName ?? target.agentID)") { return }
        guard canOperate(target), !pendingCommands.contains(target), question.resolution == .pending,
              agent(for: target)?.capabilities.contains(.answer) == true,
              Self.validAnswers(answers, for: question) else { return }
        dismissDecisionNotice(hostID: target.hostID, action: action, target: target)
        var submitted = question
        submitted.resolution = .submitting
        guard let commandOwner = reserveCommand(target) else { return }
        upsert(.question(submitted), target: target)
        let owner = decisionPresentation(.question(submitted), target: target)
        notices[.operation(target)] = nil
        defer { releaseCommand(target, owner: commandOwner) }
        do {
            try await service.answer(question.id, answers: answers, target: target, clientCommandID: UUID().uuidString)
            guard ownsCommand(target, owner: commandOwner), currentDecision(for: owner) == owner.decision else { return }
            submitted.resolution = .answered
            upsert(.question(submitted), target: target)
        } catch {
            guard ownsCommand(target, owner: commandOwner), currentDecision(for: owner) == owner.decision else { return }
            if case CompanionServiceError.rejected = error { submitted.resolution = .pending }
            else {
                submitted.resolution = .uncertain
                conversations[target, default: .init()].requiresResync = true
            }
            upsert(.question(submitted), target: target)
            fail(error, for: target)
        }
    }

    static func validAnswers(_ answers: [String: CompanionAnswer], for question: CompanionQuestion) -> Bool {
        guard question.canAnswerOnPhone, Set(answers.keys) == Set(question.prompts.map(\.id)) else { return false }
        return question.prompts.allSatisfy { prompt in
            guard let answer = answers[prompt.id] else { return false }
            switch answer {
            case .text(let text):
                return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (prompt.allowsFreeText || prompt.options.contains { $0.id == text })
            case .choices(let choices):
                return !choices.isEmpty && (prompt.allowsMultiple || choices.count == 1) && Set(choices).count == choices.count && choices.allSatisfy { choice in prompt.options.contains { $0.id == choice } }
            }
        }
    }

    func spawn(project: CompanionProjectTarget, prompt: String, provider: String?, model: String?, contractVersion: Int? = nil, access: CompanionPermissionLevel? = nil, parentAgentID: String? = nil) async -> Bool {
        guard !spawnInProgress, uncertainSpawnRequest == nil, let host = hosts.first(where: { $0.id == project.hostID }), host.connection.canOperate, host.canControl,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if let parentAgentID {
            guard host.projects.first(where: { $0.id == project.projectID })?.agents.contains(where: {
                $0.id.agentID == parentAgentID && !$0.isQuick && !$0.isDispatcher
            }) == true else { return false }
        }
        return await dispatchSpawn(.init(project: project, prompt: prompt, provider: provider,
            model: model, clientCommandID: UUID().uuidString, contractVersion: contractVersion, access: access, parentAgentID: parentAgentID))
    }

    /// Explicitly checks/re-dispatches the same idempotent request. The transport
    /// refuses expired or cross-epoch retries; a second task is never invented.
    func checkSpawnOutcome() async -> Bool {
        guard !spawnInProgress, let request = uncertainSpawnRequest,
              hosts.first(where: { $0.id == request.project.hostID })?.connection.canOperate == true else { return false }
        return await dispatchSpawn(request)
    }

    func acknowledgeReviewedSpawn() {
        guard !spawnInProgress else { return }
        uncertainSpawnRequest = nil; notices[.spawn] = nil
    }

    private func dispatchSpawn(_ request: CompanionSpawnRequest) async -> Bool {
        spawnInProgress = true
        notices[.spawn] = nil
        defer { spawnInProgress = false }
        do {
            let receipt = try await service.spawn(request)
            uncertainSpawnRequest = nil
            if let target = receipt.agentTarget { selection = target }
            return true
        } catch {
            if case CompanionServiceError.rejected = error { uncertainSpawnRequest = nil }
            else { uncertainSpawnRequest = request }
            notices[.spawn] = error.localizedDescription
            return false
        }
    }

    // MARK: Durable agents (#131, #132)

    /// Read-only UI admission token. It changes across the same connection/catalog boundaries as cached defaults.
    /// This exposes no wire field and starts no read; the info sheet uses it to reject a late create-options reply.
    func createOptionsReadGeneration(for project: CompanionProjectTarget) -> UUID? {
        guard !isShutDown,
              let host = hosts.first(where: { $0.id == project.hostID }), host.connection.canOperate,
              host.canControl, host.projects.contains(where: { $0.id == project.projectID }) else { return nil }
        return accessDefaultGenerations[project.hostID]
    }

    func createOptions(for project: CompanionProjectTarget) async throws -> CompanionCreateOptions {
        let generation = accessDefaultReadGeneration(hostID: project.hostID)
        let options = try await service.createOptions(for: project)
        if let host = accessDefaultHost(hostID: project.hostID, generation: generation),
           host.projects.contains(where: { $0.id == project.projectID }) {
            projectAccessDefaults[project] = options.defaultAccess
            agentAccessDefaults = agentAccessDefaults.filter { $0.key.hostID != project.hostID || $0.key.projectID != project.projectID }
        }
        return options
    }

    /// Creates a durable agent and opens it. Plain agents may still be setting up; managed agents are asleep.
    func create(_ request: CompanionCreateRequest) async -> Bool {
        guard !createInProgress, uncertainCreateRequest == nil, let host = hosts.first(where: { $0.id == request.project.hostID }),
              host.connection.canOperate, host.canControl,
              !request.name.isEmpty,
              (request.managedSelection == nil && request.useWorktree != true) || CompanionAgentName.problem(request.name) == nil else { return false }
        return await dispatchCreate(request)
    }

    /// Re-sends the same idempotent create, so an unconfirmed one never becomes two agents.
    func checkCreateOutcome() async -> Bool {
        guard !createInProgress, let request = uncertainCreateRequest,
              hosts.first(where: { $0.id == request.project.hostID })?.connection.canOperate == true else { return false }
        return await dispatchCreate(request)
    }

    func acknowledgeReviewedCreate() {
        guard !createInProgress else { return }
        uncertainCreateRequest = nil; notices[.create] = nil
    }

    private func dispatchCreate(_ request: CompanionCreateRequest) async -> Bool {
        createInProgress = true
        notices[.create] = nil
        defer { createInProgress = false }
        do {
            let receipt = try await service.create(request)
            uncertainCreateRequest = nil
            justCreated = receipt.target
            justCreatedContext = receipt.contextWindow
            selection = receipt.target
            return true
        } catch {
            if case CompanionServiceError.rejected = error { uncertainCreateRequest = nil }
            else { uncertainCreateRequest = request }
            notices[.create] = error.localizedDescription
            return false
        }
    }

    /// Settings are offered for durable agents on computers this device may control.
    func canEditSettings(_ target: CompanionTarget) -> Bool {
        hostMetadata(for: target)?.canControl == true && agent(for: target).map { !$0.isQuick } == true
    }
    /// Cross-entry mutation admission, independent of whether chat has loaded.
    /// Reading settings and reviewing held provider evidence keep their own authority.
    private func hasRecoveryOrSettingsMutation(_ target: CompanionTarget) -> Bool {
        settingsMutationOwners[target] != nil || hasPendingExecutionPolicyUpdate(target) || dispatcherRecoveryUnknown.contains(target) || dispatcherRecoveryPreparing.contains(target)
            || (isDispatcher(target) && (pendingCommands.contains(target) || dispatcherResetting.contains(target.hostID)))
    }
    private static let mutationPending = "The previous action is still pending or its outcome is unknown. Review it on the computer before making another change."
    func providerV2Flow(for target: CompanionTarget, requestedRuntime: String) -> CompanionProviderV2Flow {
        if let flow = providerV2Flows[target] { flow.updateRequestedRuntime(requestedRuntime); return flow }
        let flow = CompanionProviderV2Flow(target: target, service: service, requestedRuntime: requestedRuntime, canRequest: { [weak self] in
            guard let self else { return false }
            return self.canEditSettings(target) && self.host(for: target)?.providerApplyV2?.isSupported == true
                && !self.hasRecoveryOrSettingsMutation(target)
                && self.host(for: target)?.connection.canOperate == true && !self.sleepRequests.contains(target)
                && !self.pendingCommands.contains(target) && self.agent(for: target)?.isSleepingOnDesktop == true
        }, startAdvertised: { [weak self] in self?.host(for: target)?.providerStartV2?.isSupported == true })
        providerV2Flows[target] = flow
        return flow
    }
    func hasPendingProviderV2Action(_ target: CompanionTarget) -> Bool { providerV2Flows[target]?.blocksMutations == true }
    func hasPendingProviderAction(_ target: CompanionTarget) -> Bool {
        providerV2Flows[target]?.blocksMutations == true
    }
    func helperRouting(hostID: String, projectID: String? = nil, agentID: String? = nil) async throws -> CompanionHelperRouting {
        guard hosts.first(where: { $0.id == hostID })?.connection.canOperate == true else { throw CompanionServiceError.unavailable("Connect to the computer to read plan limits.") }
        return try await service.helperRouting(hostID: hostID, projectID: projectID, agentID: agentID)
    }
    func usageSummary(hostID: String, days: Int, refreshQuota: Bool = false) async throws -> CompanionUsageSummary? {
        guard hosts.first(where: { $0.id == hostID })?.connection.canOperate == true else {
            throw CompanionServiceError.unavailable("Connect to the computer to read usage.")
        }
        return try await service.usageSummary(hostID: hostID, days: days, refreshQuota: refreshQuota)
    }
    func readActionsCatalog(hostID: String) async throws -> CompanionHostRead<CompanionActionsCatalog> {
        try requireConnected(hostID, to: "read its Actions")
        return try await service.readActionsCatalog(hostID: hostID)
    }
    func readActionHistory(hostID: String, actionID: String) async throws -> CompanionHostRead<CompanionActionHistory> {
        try requireConnected(hostID, to: "read this action's history")
        return try await service.readActionHistory(hostID: hostID, actionID: actionID)
    }
    func readProjectImports(hostID: String) async throws -> CompanionHostRead<[CompanionProjectImport]> {
        try requireConnected(hostID, to: "read its repository imports")
        return try await service.readProjectImports(hostID: hostID)
    }
    private func requireConnected(_ hostID: String, to purpose: String) throws {
        guard hosts.first(where: { $0.id == hostID })?.connection.canOperate == true else {
            throw CompanionServiceError.unavailable("Connect to this computer to \(purpose).")
        }
    }
    func settings(for target: CompanionTarget) async throws -> CompanionAgentSettings {
        guard canEditSettings(target) else { throw CompanionServiceError.noControl }
        let generation = accessDefaultReadGeneration(hostID: target.hostID)
        let settings = try await service.settings(for: target)
        if let host = accessDefaultHost(hostID: target.hostID, generation: generation), host.agent(for: target) != nil {
            agentAccessDefaults[target] = settings.access?.defaultLevel
        }
        return settings
    }

    /// Context is a saved next-start choice. The shared settings writer reserves
    /// the target before reading its current catalog and sleep state.
    func setChatContextWindow(_ selection: String?, target: CompanionTarget) async throws -> CompanionAgentSettings {
        guard host(for: target)?.canControl == true else {
            throw CompanionServiceError.unavailable("This computer does not offer context setting changes from the device.")
        }
        return try await updateSettings(.init(contextWindow: selection.map(CompanionSettingsChange.Clearable.set) ?? .clear),
                                        target: target, contextFromChat: true)
    }

    private static let contextNeedsSleep = "Sleep the agent to change context. Your choice applies the next time it starts."

    func updateSettings(_ change: CompanionSettingsChange, target: CompanionTarget) async throws -> CompanionAgentSettings {
        try await updateSettings(change, target: target, contextFromChat: false)
    }

    private func updateSettings(_ change: CompanionSettingsChange, target: CompanionTarget,
                                contextFromChat: Bool) async throws -> CompanionAgentSettings {
        guard !hasRecoveryOrSettingsMutation(target), !pendingCommands.contains(target) else { throw CompanionServiceError.rejected(Self.mutationPending) }
        guard !sleepRequests.contains(target), !hasPendingProviderAction(target) else {
            throw CompanionServiceError.rejected("Wait for the computer to confirm that the agent is asleep.")
        }
        guard canEditSettings(target), host(for: target)?.connection.canOperate == true else {
            throw CompanionServiceError.unavailable("Reconnect to your computer to change this agent's settings.")
        }
        // The service may read current settings before sending a same-provider edit.
        // Reserve this target across that suspension; a rejected writer never owns/removes it.
        let reservation = try reserveSettingsMutation(target)
        defer { releaseSettingsMutation(reservation) }
        let generation = accessDefaultReadGeneration(hostID: target.hostID)
        if change.sandbox != nil || change.approvalPolicy != nil {
            guard let epoch = change.executionPolicyEpoch, host(for: target)?.controlEpoch == epoch else {
                throw CompanionServiceError.rejected("Read the original computer settings before changing execution policy.")
            }
            let id = UUID().uuidString
            pendingPolicyUpdates[target] = PendingPolicyUpdate(commandID: id, epoch: epoch)
            do {
                let saved = try await service.updateSettings(change, target: target, clientCommandID: id)
                if pendingPolicyUpdates[target]?.commandID == id { pendingPolicyUpdates[target] = nil }
                settingsRevisions[target] = UUID()
                return saved
            } catch {
                if case CompanionServiceError.uncertain = error { /* Retain the original GET-only recovery intent. */ }
                else if pendingPolicyUpdates[target]?.commandID == id { pendingPolicyUpdates[target] = nil }
                throw error
            }
        }
        let saved: CompanionAgentSettings
        if contextFromChat {
            let current = try await service.settings(for: target)
            guard settingsMutationOwners[target] == reservation.id else {
                throw CompanionServiceError.rejected(Self.mutationPending)
            }
            guard host(for: target)?.connection.canOperate == true, agent(for: target) != nil else {
                throw CompanionServiceError.unavailable("Reconnect to the computer to change context.")
            }
            let selection: String?
            switch change.contextWindow {
            case .some(.set(let value)): selection = value
            case .some(.clear): selection = nil
            case .none: throw CompanionServiceError.rejected("No context choice was supplied.")
            }
            guard let context = current.contextWindow else {
                throw CompanionServiceError.rejected("This computer does not report a saved context setting.")
            }
            // The desktop owns editability per target. Dispatcher advertises always;
            // regular agents advertise sleeping. Recheck the live catalog as well as
            // the read receipt when a sleep-only choice could have raced a wake.
            if context.editable == .sleeping,
               !current.sleeping || agent(for: target)?.isSleepingOnDesktop != true {
                throw CompanionServiceError.rejected(Self.contextNeedsSleep)
            }
            guard context.canEdit(sleeping: current.sleeping)
                    || (selection == nil && context.canReset(sleeping: current.sleeping)) else {
                throw CompanionServiceError.rejected(context.availabilityReason ?? "This context setting cannot be changed now.")
            }
            if selection == context.value { saved = current }
            else {
                guard let permitted = context.change(to: selection) else {
                    throw CompanionServiceError.rejected("That context choice is no longer offered. Refresh the menu and choose again.")
                }
                saved = try await service.updateSettings(permitted, target: target, clientCommandID: UUID().uuidString)
                    .keepingOptions(of: current)
            }
        } else if let provider = change.orchestrator {
            // Resolve the same-provider no-op here so ownership can be checked AFTER
            // the read and BEFORE any mixed edit is forwarded. The service retains its
            // independent provider enforcement for every other caller.
            let current = try await service.settings(for: target)
            guard settingsMutationOwners[target] == reservation.id else { throw CompanionServiceError.rejected(Self.mutationPending) }
            guard provider == (current.orchestrator.value ?? current.resolvedOrchestrator) else {
                throw CompanionServiceError.rejected(CompanionProviderReason.message("provider_change_requires_preview"))
            }
            var permitted = change
            permitted.orchestrator = nil
            if permitted.isEmpty { saved = current }
            else { saved = try await service.updateSettings(permitted, target: target, clientCommandID: UUID().uuidString) }
        } else {
            saved = try await service.updateSettings(change, target: target, clientCommandID: UUID().uuidString)
        }
        // An old receipt remains evidence, but must not update the replacement's local state.
        guard settingsMutationOwners[target] == reservation.id else { return saved }
        if let host = accessDefaultHost(hostID: target.hostID, generation: generation), host.agent(for: target) != nil {
            agentAccessDefaults[target] = saved.access?.defaultLevel
        }
        settingsRevisions[target] = UUID()
        return saved
    }

    func pendingRemoteWorkflowScopes(hostID: String) -> [CompanionRemoteWorkflow] {
        pendingRemoteWorkflows.keys.filter { $0.hostID == hostID }.sorted { String(describing: $0) < String(describing: $1) }
    }
    func hasPendingRemoteWorkflow(_ scope: CompanionRemoteWorkflow) -> Bool { pendingRemoteWorkflows[scope] != nil }
    func isRemoteWorkflowBusy(_ scope: CompanionRemoteWorkflow) -> Bool { remoteWorkflowOwners[scope] != nil }

    func handoffs(for target: CompanionTarget, cursor: String? = nil) async throws -> CompanionHandoffListRead {
        guard !isShutDown else { throw CompanionServiceError.unavailable("This device session has ended.") }
        return try await service.handoffs(for: target, cursor: cursor)
    }
    func handoffTargets(for target: CompanionTarget, responseID: String? = nil) async throws -> CompanionHandoffChoicesRead {
        guard !isShutDown else { throw CompanionServiceError.unavailable("This device session has ended.") }
        return try await service.handoffTargets(for: target, responseID: responseID)
    }
    func managedHooks(_ request: CompanionManagedHookRequest, target: CompanionTarget) async throws -> CompanionManagedHookReply {
        guard !isShutDown else { throw CompanionServiceError.unavailable("This device session has ended.") }
        return try await service.managedHooks(request, target: target)
    }
    func groupRoles(for target: CompanionGroupTarget) async throws -> CompanionGroupRoleRead {
        guard !isShutDown else { throw CompanionServiceError.unavailable("This device session has ended.") }
        return try await service.groupRoles(for: target)
    }
    func performHandoff(_ intent: AnnexHandoffIntent, target: CompanionTarget, list: CompanionHandoffListRead?, choices: CompanionHandoffChoicesRead?) async throws -> CompanionHandoffToolResult {
        try await submitRemoteWorkflow(.handoff(target), settled: { _ in true }) { id in
            try await service.performHandoff(intent, target: target, list: list, choices: choices, clientCommandID: id)
        }
    }
    func checkHandoff(_ target: CompanionTarget) async throws -> CompanionHandoffToolResult {
        try await checkRemoteWorkflow(.handoff(target), settled: { _ in true }) { id in
            try await service.checkHandoff(target, clientCommandID: id)
        }
    }
    func createGroup(_ request: AnnexGroupCreate, hostID: String) async throws -> CompanionGroupCreateResult {
        try await submitRemoteWorkflow(.groupCreate(hostID), settled: { _ in true }) { id in
            try await service.createGroup(request, hostID: hostID, clientCommandID: id)
        }
    }
    func checkGroupCreate(hostID: String) async throws -> CompanionGroupCreateResult {
        try await checkRemoteWorkflow(.groupCreate(hostID), settled: { _ in true }) { id in
            try await service.checkGroupCreate(hostID: hostID, clientCommandID: id)
        }
    }
    func changeGroupRole(_ role: AnnexGroupRoleChange.Role, mode: AnnexGroupRoleChange.Mode, agentID: String, using read: CompanionGroupRoleRead) async throws -> CompanionGroupRoleResult {
        try await submitRemoteWorkflow(.groupRole(read.target), settled: { $0.outcome.state == .settled && $0.outcome.applied != nil }) { id in
            try await service.changeGroupRole(.init(operation: id, groupID: read.target.groupID, agentID: agentID, role: role, mode: mode, revision: read.view.revision), using: read)
        }
    }
    func checkGroupRole(_ target: CompanionGroupTarget) async throws -> CompanionGroupRoleResult {
        try await checkRemoteWorkflow(.groupRole(target), settled: { $0.outcome.state == .settled && $0.outcome.applied != nil }) { id in
            try await service.checkGroupRole(target, operation: id)
        }
    }

    private func submitRemoteWorkflow<Result>(_ scope: CompanionRemoteWorkflow, settled: (Result) -> Bool,
                                              operation: @MainActor (String) async throws -> Result) async throws -> Result {
        guard pendingRemoteWorkflows[scope] == nil, remoteWorkflowOwners[scope] == nil else {
            throw CompanionServiceError.uncertain("Check the original request before saving another one.")
        }
        guard !isShutDown, let host = hosts.first(where: { $0.id == scope.hostID }), host.connection.canOperate,
              let epoch = host.controlEpoch else { throw CompanionServiceError.unavailable("Reconnect to the paired computer before saving.") }
        let pending = PendingRemoteWorkflow(commandID: UUID().uuidString.lowercased(), epoch: epoch)
        pendingRemoteWorkflows[scope] = pending
        return try await runRemoteWorkflow(scope, pending: pending, settled: settled, operation: operation)
    }

    private func checkRemoteWorkflow<Result>(_ scope: CompanionRemoteWorkflow, settled: (Result) -> Bool,
                                             operation: @MainActor (String) async throws -> Result) async throws -> Result {
        guard !isShutDown, remoteWorkflowOwners[scope] == nil, let pending = pendingRemoteWorkflows[scope],
              let host = hosts.first(where: { $0.id == scope.hostID }), host.connection.canOperate,
              host.controlEpoch == pending.epoch else {
            throw CompanionServiceError.uncertain("Reconnect to the original computer to check this request. If it restarted, review the result there.")
        }
        return try await runRemoteWorkflow(scope, pending: pending, settled: settled, operation: operation)
    }

    private func runRemoteWorkflow<Result>(_ scope: CompanionRemoteWorkflow, pending: PendingRemoteWorkflow, settled: (Result) -> Bool,
                                           operation: @MainActor (String) async throws -> Result) async throws -> Result {
        let owner = UUID()
        remoteWorkflowOwners[scope] = owner
        defer { if remoteWorkflowOwners[scope] == owner { remoteWorkflowOwners[scope] = nil } }
        do {
            let result = try await operation(pending.commandID)
            guard !isShutDown, pendingRemoteWorkflows[scope]?.commandID == pending.commandID,
                  hosts.first(where: { $0.id == scope.hostID })?.controlEpoch == pending.epoch else {
                throw CompanionServiceError.uncertain("The original computer changed while checking this request. Review its result there.")
            }
            if settled(result) { pendingRemoteWorkflows[scope] = nil }
            return result
        } catch {
            if case CompanionServiceError.uncertain = error { /* Preserve only the original GET recovery intent. */ }
            else if pendingRemoteWorkflows[scope]?.commandID == pending.commandID { pendingRemoteWorkflows[scope] = nil }
            throw error
        }
    }

    func hasPendingExecutionPolicyUpdate(_ target: CompanionTarget) -> Bool { pendingPolicyUpdates[target] != nil }

    func checkExecutionPolicyUpdate(_ target: CompanionTarget) async throws -> CompanionAgentSettings {
        guard let pending = pendingPolicyUpdates[target], canEditSettings(target),
              host(for: target)?.connection.canOperate == true else {
            throw CompanionServiceError.uncertain("Reconnect to the original computer to check this policy request.")
        }
        guard host(for: target)?.controlEpoch == pending.epoch else {
            throw CompanionServiceError.rejected("The original computer restarted. Check its policy there before making a fresh edit.")
        }
        let reservation = try reserveSettingsMutation(target)
        defer { releaseSettingsMutation(reservation) }
        do {
            let current = try await service.checkExecutionPolicyUpdate(target: target, clientCommandID: pending.commandID)
            if pendingPolicyUpdates[target]?.commandID == pending.commandID { pendingPolicyUpdates[target] = nil }
            settingsRevisions[target] = UUID()
            return current
        } catch {
            if case CompanionServiceError.rejected = error,
               pendingPolicyUpdates[target]?.commandID == pending.commandID { pendingPolicyUpdates[target] = nil }
            throw error
        }
    }

    /// Explicit human acknowledgement retires uncertainty, never retries the mutation.
    func acknowledgeExecutionPolicyOutcome(_ target: CompanionTarget) {
        guard settingsMutationOwners[target] == nil else { return }
        pendingPolicyUpdates[target] = nil
    }

    private func accessDefaultReadGeneration(hostID: String) -> UUID? {
        guard !isShutDown, hosts.contains(where: { $0.id == hostID && $0.connection.canOperate }) else { return nil }
        if accessDefaultGenerations[hostID] == nil { accessDefaultGenerations[hostID] = UUID() }
        return accessDefaultGenerations[hostID]
    }

    private func accessDefaultHost(hostID: String, generation: UUID?) -> CompanionHost? {
        guard !isShutDown, let generation, accessDefaultGenerations[hostID] == generation else { return nil }
        return hosts.first { $0.id == hostID && $0.connection.canOperate }
    }

    private func reconcileAccessDefaults(in incoming: [CompanionHost]) {
        let connected = Set(incoming.filter { $0.connection.canOperate }.map(\.id))
        if accessDefaultGenerations.keys.contains(where: { !connected.contains($0) }) {
            accessDefaultGenerations = accessDefaultGenerations.filter { connected.contains($0.key) }
        }
        var unchangedHosts: Set<String> = []
        for host in incoming where host.connection.canOperate {
            let previous = hosts.first { $0.id == host.id }
            let unchanged = previous?.connection.canOperate == true
                && previous?.controlEpoch == host.controlEpoch && previous?.endpoint == host.endpoint
            if unchanged { unchangedHosts.insert(host.id) }
            let sameProjects = previous.map { Set($0.projects.map(\.id)) == Set(host.projects.map(\.id)) } ?? false
            let sameAgents = previous.map { Set($0.allAgents.map(\.id)) == Set(host.allAgents.map(\.id)) } ?? false
            if !unchanged || !sameProjects || !sameAgents || accessDefaultGenerations[host.id] == nil {
                accessDefaultGenerations[host.id] = UUID()
            }
        }
        let projects = Set(incoming.flatMap { host in
            host.projects.map { CompanionProjectTarget(hostID: host.id, projectID: $0.id) }
        })
        let agents = Set(incoming.flatMap { $0.allAgents.map(\.id) })
        if projectAccessDefaults.keys.contains(where: { !unchangedHosts.contains($0.hostID) || !projects.contains($0) }) {
            projectAccessDefaults = projectAccessDefaults.filter { unchangedHosts.contains($0.key.hostID) && projects.contains($0.key) }
        }
        if agentAccessDefaults.keys.contains(where: { !unchangedHosts.contains($0.hostID) || !agents.contains($0) }) {
            agentAccessDefaults = agentAccessDefaults.filter { unchangedHosts.contains($0.key.hostID) && agents.contains($0.key) }
        }
    }

    func reconnect(hostID: String) async {
        clearAlreadyCheckingAppUpdate(hostID: hostID)
        await service.reconnect(hostID: hostID)
    }

    private func clearAlreadyCheckingAppUpdate(hostID: String) {
        guard appUpdateChecksAlreadyRunning.removeValue(forKey: hostID) != nil else { return }
        notices[.appUpdateCheck(hostID: hostID)] = nil
    }

    // MARK: Dispatcher (#2533)

    /// Hosts whose Dispatcher is being turned on or off, and why the last change failed.
    private(set) var dispatcherSwitching: Set<String> = []
    /// Turns a desktop's Dispatcher on or off. Its row appears or goes when the desktop's snapshot follows.
    func setDispatcher(enabled: Bool, hostID: String) async {
        guard let host = hosts.first(where: { $0.id == hostID }), let dispatcher = host.dispatcher, !dispatcherSwitching.contains(hostID) else { return }
        guard host.connection.canOperate else { notices[.dispatcher(hostID: hostID)] = "Reconnect to your computer to change the Dispatcher."; return }
        if enabled, let blocker = dispatcher.turnOnBlocker { notices[.dispatcher(hostID: hostID)] = blocker; return }
        dispatcherSwitching.insert(hostID)
        notices[.dispatcher(hostID: hostID)] = nil
        defer { dispatcherSwitching.remove(hostID) }
        do { try await service.setDispatcher(enabled: enabled, hostID: hostID, clientCommandID: UUID().uuidString) }
        catch { notices[.dispatcher(hostID: hostID)] = error.localizedDescription }
    }

    // MARK: Settings > Dispatcher (#338)

    /// A Clear chat or Forget everything waiting on the person. Shown as its own confirmation.
    var dispatcherResetPrompt: CompanionDispatcherResetPrompt?
    /// Changes when the person leaves a screen that asks for a reset. A destructive confirmation appears only
    /// right after their own tap, on the screen and the connection they tapped it on (#921).
    @ObservationIgnored private var dispatcherResetVisit = UUID()
    private func dispatcherResetStillWanted(hostID: String) -> () -> Bool {
        let visit = dispatcherResetVisit, epoch = hosts.first { $0.id == hostID }?.controlEpoch
        return { [unowned self] in
            !isShutDown && dispatcherResetVisit == visit && hosts.first { $0.id == hostID }?.controlEpoch == epoch
        }
    }
    func leaveDispatcherReset() {
        dispatcherResetVisit = UUID()
        dispatcherResetPrompt = nil
    }
    /// Hosts with a reset on its way to the desktop.
    private(set) var dispatcherResetting: Set<String> = []
    private(set) var dispatcherRecoveryPreparing: Set<CompanionTarget> = []
    /// A read cannot establish whether a lost clear-chat command ran. Never retry it with a new ID.
    private(set) var dispatcherRecoveryUnknown: Set<CompanionTarget> = []
    var dispatcherChatPrompt: CompanionDispatcherChatPrompt?
    private var claimedDispatcherChatActions: [UUID: CompanionDispatcherChatPrompt] = [:]
    private var claimedDispatcherNewChats: [UUID: (CompanionDispatcherResetPrompt, CompanionTarget)] = [:]

    func askDispatcherChatAction(_ action: CompanionDispatcherChatPrompt.Action, target: CompanionTarget) {
        guard let recovery = dispatcherRecovery(for: target),
              action == .interrupt ? recovery.canInterrupt : recovery.canStop,
              let epoch = host(for: target)?.controlEpoch, !epoch.isEmpty,
              let session = conversation(for: target).sessionID, !session.isEmpty else { return }
        dispatcherChatPrompt = .init(action: action, target: target, epoch: epoch, sessionID: session,
                                    name: recovery.name, hostName: recovery.hostName)
    }

    /// Claim synchronously in the human's Button action, before SwiftUI dismisses its presentation.
    func claimDispatcherChatAction(_ prompt: CompanionDispatcherChatPrompt) -> UUID? {
        guard dispatcherChatPrompt == prompt,
              let recovery = dispatcherRecovery(for: prompt.target),
              prompt.action == .interrupt ? recovery.canInterrupt : recovery.canStop else { return nil }
        let claim = UUID()
        guard reserveCommand(prompt.target, owner: claim) != nil else { return nil }
        dispatcherChatPrompt = nil
        claimedDispatcherChatActions[claim] = prompt
        return claim
    }

    func confirmDispatcherChatAction(_ claim: UUID) async {
        guard let prompt = claimedDispatcherChatActions.removeValue(forKey: claim) else { return }
        guard releaseCommand(prompt.target, owner: claim) else {
            if !isShutDown { notices[.operation(prompt.target)] = "This chat changed. Review its current state before another action." }
            return
        }
        guard let recovery = dispatcherRecovery(for: prompt.target),
              host(for: prompt.target)?.controlEpoch == prompt.epoch,
              conversation(for: prompt.target).sessionID == prompt.sessionID,
              prompt.action == .interrupt ? recovery.canInterrupt : recovery.canStop else {
            notices[.operation(prompt.target)] = "This chat changed. Review its current state before another action."
            return
        }
        switch prompt.action {
        case .interrupt: await cancel(prompt.target)
        case .stop: await sleepAgent(prompt.target)
        }
    }

    func dispatcherRecovery(for target: CompanionTarget) -> CompanionDispatcherRecovery? {
        guard !isShutDown, let host = host(for: target), host.isDispatcher(target), let agent = agent(for: target) else { return nil }
        let ready = canOperate(target) && host.dispatcher?.enabled == true
            && !pendingCommands.contains(target) && !dispatcherResetting.contains(host.id)
            && !dispatcherRecoveryPreparing.contains(target)
        let reason: String?
        if dispatcherRecoveryUnknown.contains(target) { reason = CompanionDispatcherRecovery.unknownReset }
        else if !host.connection.canOperate { reason = "Reconnect to \(host.name) before controlling this chat." }
        else if host.dispatcher?.enabled != true { reason = "This Dispatcher isn't available for chat recovery on \(host.name)." }
        else if !ready { reason = "Wait for the current action and conversation refresh to finish." }
        else { reason = nil }
        let hasSession = conversation(for: target).sessionID?.isEmpty == false && host.controlEpoch?.isEmpty == false
        return .init(target: target, name: agent.displayName, hostName: host.name,
                     canInterrupt: ready && hasSession && agent.status == .working && agent.capabilities.contains(.cancel),
                     canStop: ready && hasSession && canSleep(target),
                     canStartNewChat: ready && canEditDispatcherSettings(hostID: host.id), unavailableReason: reason)
    }

    /// Read a fresh host/principal-bound confirmation for exactly the visible chat the person opened.
    func askDispatcherRecoveryNewChat(_ target: CompanionTarget) async {
        guard dispatcherRecovery(for: target)?.canStartNewChat == true else { return }
        dispatcherRecoveryPreparing.insert(target)
        notices[.dispatcherReset(hostID: target.hostID)] = nil
        defer { dispatcherRecoveryPreparing.remove(target) }
        let stillWanted = dispatcherResetStillWanted(hostID: target.hostID)
        do {
            let settings = try await service.dispatcherSettings(hostID: target.hostID)
            guard stillWanted() else { return }
            guard !isShutDown, isDispatcher(target), settings.agentID == target.agentID,
                  canOperate(target), !pendingCommands.contains(target),
                  !dispatcherResetting.contains(target.hostID),
                  canEditDispatcherSettings(hostID: target.hostID), host(for: target)?.connection.canOperate == true,
                  let prompt = CompanionDispatcherResetPrompt(.clearChat, settings: settings, hostID: target.hostID) else {
                throw CompanionServiceError.unavailable("This Dispatcher changed. Reopen its recovery controls and review it again.")
            }
            dispatcherResetPrompt = prompt
        } catch { notices[.dispatcherReset(hostID: target.hostID)] = error.localizedDescription }
    }

    func claimDispatcherRecoveryNewChat(_ prompt: CompanionDispatcherResetPrompt, target: CompanionTarget) -> UUID? {
        guard dispatcherResetPrompt == prompt, prompt.reset == .clearChat, prompt.hostID == target.hostID,
              dispatcherRecovery(for: target)?.canStartNewChat == true else { return nil }
        let claim = UUID()
        guard reserveCommand(target, owner: claim) != nil else { return nil }
        dispatcherResetPrompt = nil
        claimedDispatcherNewChats[claim] = (prompt, target)
        return claim
    }

    func confirmDispatcherRecoveryNewChat(_ claim: UUID) async {
        guard let (prompt, target) = claimedDispatcherNewChats.removeValue(forKey: claim) else { return }
        guard releaseCommand(target, owner: claim) else {
            if !isShutDown { notices[.dispatcherReset(hostID: target.hostID)] = "This Dispatcher changed. Review its current state before starting a new chat." }
            return
        }
        guard dispatcherRecovery(for: target)?.canStartNewChat == true else {
            notices[.dispatcherReset(hostID: target.hostID)] = "This Dispatcher changed. Review its current state before starting a new chat."
            return
        }
        guard let commandOwner = reserveCommand(target) else { return }
        dispatcherResetting.insert(target.hostID)
        defer { releaseCommand(target, owner: commandOwner); dispatcherResetting.remove(target.hostID) }
        do {
            let outcome = try await service.resetDispatcher(prompt, clientCommandID: UUID().uuidString)
            guard ownsCommand(target, owner: commandOwner) else { return }
            notices[.dispatcherReset(hostID: target.hostID)] = outcome.message
        } catch CompanionDispatcherSettingsError.stale(let fresh) {
            guard ownsCommand(target, owner: commandOwner), isDispatcher(target), fresh.agentID == target.agentID else { return }
            dispatcherResetPrompt = CompanionDispatcherResetPrompt(.clearChat, settings: fresh, hostID: target.hostID,
                changed: CompanionDispatcherResetPrompt.changes(.clearChat, from: dispatcherSettings(hostID: target.hostID), to: fresh))
        } catch {
            guard ownsCommand(target, owner: commandOwner) else { return }
            if case CompanionServiceError.uncertain = error { dispatcherRecoveryUnknown.insert(target) }
            notices[.dispatcherReset(hostID: target.hostID)] = error.localizedDescription
        }
    }

    /// The host offers Settings > Dispatcher and its Dispatcher is on.
    func canEditDispatcherSettings(hostID: String) -> Bool {
        !dispatcherRecoveryUnknown.contains(where: { $0.hostID == hostID }) && canReadDispatcherSettings(hostID: hostID)
    }
    private func canReadDispatcherSettings(hostID: String) -> Bool {
        guard let host = hostMetadata(forHostID: hostID) else { return false }
        return host.canControl && host.dispatcherEnabled
    }
    /// The last settings the desktop sent, kept current by the service.
    func dispatcherSettings(hostID: String) -> CompanionDispatcherSettings? {
        hostState(forHostID: hostID).dispatcherSettings
    }
    func loadDispatcherSettings(hostID: String) async throws -> CompanionDispatcherSettings {
        guard canReadDispatcherSettings(hostID: hostID) else { throw CompanionServiceError.unavailable(CompanionDispatcherSettings.unavailable) }
        return try await service.dispatcherSettings(hostID: hostID)
    }
    func updateDispatcher(_ update: AnnexDispatcherUpdate, hostID: String) async throws -> CompanionDispatcherSettings {
        let reservation = try reserveDispatcherSettingsMutation(hostID)
        defer { if let reservation { releaseSettingsMutation(reservation) } }
        let saved = try await service.updateDispatcher(update, hostID: hostID, clientCommandID: UUID().uuidString)
        if reservation.map({ settingsMutationOwners[$0.target] == $0.id }) ?? true { invalidateDispatcherSettings(hostID: hostID) }
        return saved
    }
    func setDispatcherModels(_ models: AnnexDispatcherModels, hostID: String) async throws -> CompanionDispatcherSettings {
        let reservation = try reserveDispatcherSettingsMutation(hostID)
        defer { if let reservation { releaseSettingsMutation(reservation) } }
        let saved = try await service.setDispatcherModels(models, hostID: hostID, clientCommandID: UUID().uuidString)
        if reservation.map({ settingsMutationOwners[$0.target] == $0.id }) ?? true { invalidateDispatcherSettings(hostID: hostID) }
        return saved
    }
    private func invalidateDispatcherSettings(hostID: String) {
        if let target = hosts.first(where: { $0.id == hostID })?.dispatcher?.agent?.id {
            settingsRevisions[target] = UUID()
        }
    }
    private func requireDispatcherConnection(_ hostID: String) throws {
        guard canEditDispatcherSettings(hostID: hostID) else { throw CompanionServiceError.unavailable(CompanionDispatcherSettings.unavailable) }
        guard !dispatcherResetting.contains(hostID) else { throw CompanionServiceError.rejected(Self.mutationPending) }
        if let target = hosts.first(where: { $0.id == hostID })?.dispatcher?.agent?.id {
            guard !hasRecoveryOrSettingsMutation(target), !hasPendingProviderAction(target), !sleepRequests.contains(target) else {
                throw CompanionServiceError.rejected(Self.mutationPending)
            }
        }
        guard hosts.first(where: { $0.id == hostID })?.connection.canOperate == true else {
            throw CompanionServiceError.unavailable("Reconnect to your computer to change the Dispatcher.")
        }
    }
    private func reserveDispatcherSettingsMutation(_ hostID: String) throws -> SettingsMutationReservation? {
        try requireDispatcherConnection(hostID)
        guard let target = hosts.first(where: { $0.id == hostID })?.dispatcher?.agent?.id else { return nil }
        return try reserveSettingsMutation(target)
    }
    private func reserveSettingsMutation(_ target: CompanionTarget) throws -> SettingsMutationReservation {
        guard !pendingCommands.contains(target), settingsMutationOwners[target] == nil else { throw CompanionServiceError.rejected(Self.mutationPending) }
        let reservation = SettingsMutationReservation(target: target, id: UUID())
        guard reserveCommand(target, owner: reservation.id) != nil else { throw CompanionServiceError.rejected(Self.mutationPending) }
        settingsMutationOwners[target] = reservation.id
        return reservation
    }
    private func releaseSettingsMutation(_ reservation: SettingsMutationReservation) {
        guard settingsMutationOwners[reservation.target] == reservation.id else { return }
        settingsMutationOwners[reservation.target] = nil
        releaseCommand(reservation.target, owner: reservation.id)
    }
    /// Reads the settings right before asking, so the confirmation is as fresh as it can be, then asks.
    func askDispatcherReset(_ reset: CompanionDispatcherReset, hostID: String) async {
        guard !dispatcherResetting.contains(hostID) else { return }
        notices[.dispatcherReset(hostID: hostID)] = nil
        let stillWanted = dispatcherResetStillWanted(hostID: hostID)
        do {
            try requireDispatcherConnection(hostID)
            let settings = try await service.dispatcherSettings(hostID: hostID)
            guard stillWanted() else { return }
            // A provider/recovery action may have taken ownership during this read.
            try requireDispatcherConnection(hostID)
            guard let prompt = CompanionDispatcherResetPrompt(reset, settings: settings, hostID: hostID) else {
                notices[.dispatcherReset(hostID: hostID)] = "This computer didn't offer a confirmation for \(reset.action). Try again."
                return
            }
            dispatcherResetPrompt = prompt
        } catch { notices[.dispatcherReset(hostID: hostID)] = error.localizedDescription }
    }
    func cancelDispatcherReset() { dispatcherResetPrompt = nil }
    /// Sends the confirmed reset once. A stale confirmation did nothing: the person is asked again with what changed.
    func confirmDispatcherReset(_ prompt: CompanionDispatcherResetPrompt) async {
        let hostID = prompt.hostID
        guard !dispatcherResetting.contains(hostID) else { return }
        let asked = dispatcherSettings(hostID: hostID)
        let stillWanted = dispatcherResetStillWanted(hostID: hostID)
        do {
            try requireDispatcherConnection(hostID)
            if dispatcherResetPrompt?.id == prompt.id { dispatcherResetPrompt = nil }
            // Admit before reserving our own reset; no suspension separates these steps.
            dispatcherResetting.insert(hostID)
            defer { dispatcherResetting.remove(hostID) }
            let outcome = try await service.resetDispatcher(prompt, clientCommandID: UUID().uuidString)
            invalidateDispatcherSettings(hostID: hostID)
            notices[.dispatcherReset(hostID: hostID)] = outcome.message
        } catch CompanionDispatcherSettingsError.stale(let fresh) {
            let changed = CompanionDispatcherResetPrompt.changes(prompt.reset, from: asked, to: fresh)
            if stillWanted(), let again = CompanionDispatcherResetPrompt(prompt.reset, settings: fresh, hostID: hostID, changed: changed) {
                dispatcherResetPrompt = again
            } else { notices[.dispatcherReset(hostID: hostID)] = changed }
        } catch { notices[.dispatcherReset(hostID: hostID)] = error.localizedDescription }
    }

    // MARK: Project page (#158)

    /// The project's "Finished, waiting on you", newest first.
    func finished(in project: CompanionProjectTarget) -> [CompanionFinishedRun] {
        guard let host = hosts.first(where: { $0.id == project.hostID }) else { return [] }
        let exited = host.projects.first { $0.id == project.projectID }?.agents ?? []
        return CompanionFinishedRuns.merged(desktop: host.finishedQuickAgents?[project.projectID] ?? [], exited: exited,
                                            dismissed: dismissedFinished, now: Date())
            .filter { !pendingFinishedRemovals.contains($0.target) }
    }
    /// Dismisses a run on its desktop: gone at once, back with the reason if the desktop refuses.
    func dismissFinished(_ target: CompanionTarget) async {
        let project = CompanionProjectTarget(hostID: target.hostID, projectID: target.projectID)
        await changeFinished(project, removing: [target]) { [service] id in
            try await service.dismissFinishedQuick(target, clientCommandID: id)
        }
    }
    /// The desktop's "Clear all", for one project.
    func clearFinished(in project: CompanionProjectTarget) async {
        await changeFinished(project, removing: finished(in: project).map(\.target)) { [service] id in
            try await service.clearFinishedQuick(project, clientCommandID: id)
        }
    }
    private func changeFinished(_ project: CompanionProjectTarget, removing targets: [CompanionTarget],
                                send: (String) async throws -> [CompanionFinishedRun]) async {
        guard hosts.first(where: { $0.id == project.hostID })?.connection.canOperate == true else {
            notices[.finished] = "Reconnect to your computer to change its finished list."
            return
        }
        notices[.finished] = nil
        pendingFinishedRemovals.formUnion(targets)
        defer { pendingFinishedRemovals.subtract(targets) }
        do {
            let confirmed = try await send(UUID().uuidString)
            if let index = hosts.firstIndex(where: { $0.id == project.hostID }), hosts[index].finishedQuickAgents != nil {
                hosts[index].finishedQuickAgents?[project.projectID] = confirmed
            }
            dismissedFinished.formUnion(targets)
        } catch {
            notices[.finished] = error.localizedDescription
        }
    }

    /// Durable agents asleep in a project, which a first message wakes (the desktop's "Wake a sleeping agent").
    func sleepingAgents(in project: CompanionProjectTarget) -> [CompanionAgent] {
        (hosts.first { $0.id == project.hostID }?.projects.first { $0.id == project.projectID }?.agents ?? [])
            .filter { !$0.isQuick && $0.status.dot == .sleeping }
    }

    /// Wakes a sleeping agent with a message and opens its chat, where the message's delivery shows.
    /// A message to a sleeping agent starts its session; the chat has to be read first to know it can.
    func wake(_ target: CompanionTarget, message: String, choice: CompanionWakeChoice? = nil) async {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isShutDown, !Task.isCancelled else { return }
        guard host(for: target)?.connection.canOperate == true else {
            if agent(for: target) != nil { selection = target }
            notices[.operation(target)] = "Wake message wasn't sent. Reconnect to your computer and try again."
            return
        }
        // Own the needed read before opening: selection's observer must not start a
        // background reload that this action cannot await. A pre-existing read stays external.
        let current = conversation(for: target)
        let owner: HistoryLoadOwner? = !current.isLoading && (!current.isLoaded || current.requiresResync) ? beginLoad(target) : nil
        selection = target
        if let owner { await finishLoad(target, owner: owner) }
        guard !isShutDown, !Task.isCancelled else { return }
        guard canSend(target) else {
            let conversation = conversation(for: target)
            if let error = conversation.error { notices[.operation(target)] = "Wake message wasn't sent because conversation history couldn't be loaded: \(error)" }
            else if host(for: target)?.connection.canOperate != true { notices[.operation(target)] = "Wake message wasn't sent. Reconnect to your computer and try again." }
            else if isDispatcherVoiceLocked(target) { notices[.operation(target)] = CompanionDispatcher.voiceCallActiveRefusal }
            else if conversation.isLoading { notices[.operation(target)] = "Wake message wasn't sent because history is still loading. Try again when it finishes." }
            else if conversation.requiresResync { notices[.operation(target)] = "Wake message wasn't sent because the conversation needs to refresh. Try again after it refreshes." }
            else if !canOperate(target) || pendingCommands.contains(target) { notices[.operation(target)] = "Wake message wasn't sent. Wait for the current action to finish before trying again." }
            else if agent(for: target) == nil { notices[.operation(target)] = "Wake message wasn't sent because this agent is no longer available." }
            else { notices[.operation(target)] = "Wake message wasn't sent. This agent doesn't support messages from your device. Open it on your computer." }
            return
        }
        // This action owns a separate text-only message. The composer's draft, images and
        // first-message choice belong to the person and must survive both success and refusal.
        let commandID = UUID().uuidString
        let outgoing = CompanionMessage(id: "local-\(commandID)", role: .user, text: text,
                                        timestamp: Date(), delivery: .sending, clientCommandID: commandID)
        conversations[target, default: .init()].items.append(.message(outgoing))
        let outcome = await submit(outgoing, to: target, wakeChoice: choice ?? firstMessageChoice(for: target), removeOptimisticOnVoiceLock: false)
        if let refusal = outcome.refusal {
            notices[.operation(target)] = refusal
        }
    }

    func changes(for project: CompanionProjectTarget) async throws -> CompanionChanges {
        guard hosts.first(where: { $0.id == project.hostID })?.connection.canOperate == true else {
            throw CompanionServiceError.unavailable("Reconnect to your computer to see its changes.")
        }
        return try await service.changes(for: project)
    }
    func diff(of file: CompanionChangedFile, in project: CompanionProjectTarget) async throws -> CompanionFileDiff {
        guard hosts.first(where: { $0.id == project.hostID })?.connection.canOperate == true else {
            throw CompanionServiceError.unavailable("Reconnect to your computer to see this file's changes.")
        }
        return try await service.diff(of: file, in: project)
    }
    /// A project's pins, mark and idle flag when its desktop shares them, with any change still on its way.
    /// Nil until the desktop has sent some: nothing is pinned or idle, and neither can be changed.
    func sharedProjectState(_ project: CompanionProjectTarget) -> CompanionProjectState? {
        let own = rawProjectState(project)
        guard let entry = projectEntry(containing: project), let group = linkedProjectState(entry) else { return own }
        // Only Pin/Inactive are shared. Keep this copy's raw activity and idle inputs.
        var state = own ?? .init()
        state.linked = true
        state.pinned = group.pinned
        state.inactive = !group.pinned && group.inactive
        if group.pinned { state.idle = false }
        else if group.inactive { state.idle = true }
        else if let link = entry.linkID, let pending = pendingLinkedProjectStates[link] { state.idle = pending.idle }
        return state
    }
    private func rawProjectState(_ project: CompanionProjectTarget) -> CompanionProjectState? {
        guard let host = hosts.first(where: { $0.id == project.hostID }), let states = host.projectState else { return nil }
        return pendingProjectStates[project] ?? states[project.projectID] ?? .init()
    }
    /// One capable replica supplies the group's shared values; never union stale replicas.
    private func linkedProjectStateSource(_ entry: CompanionProjectEntry, connectedOnly: Bool = false) -> CompanionProjectMember? {
        guard entry.isLinked else { return nil }
        let members = entry.members.compactMap { member -> CompanionProjectMember? in
            guard let host = hosts.first(where: { $0.id == member.host.id }),
                  let project = host.projects.first(where: { $0.id == member.project.id }) else { return nil }
            return .init(host: host, project: project)
        }
        let eligible = members.filter {
            $0.host.canControl && rawProjectState($0.id)?.linked == true
                && (!connectedOnly || $0.host.connection.canOperate)
        }
        let connected = eligible.filter { $0.host.connection.canOperate }
        let candidates = connected.isEmpty ? eligible : connected
        return candidates.first { $0.id == entry.linkID.flatMap { linkedProjectStateSources[$0] } } ?? candidates.first
    }
    func linkedProjectState(_ entry: CompanionProjectEntry) -> CompanionProjectState? {
        guard let source = linkedProjectStateSource(entry) else { return nil }
        return entry.linkID.flatMap { pendingLinkedProjectStates[$0] } ?? rawProjectState(source.id)
    }
    func canChangeLinkedProjectState(_ entry: CompanionProjectEntry) -> Bool {
        !isShutDown && linkedProjectStateSource(entry, connectedOnly: true) != nil
            && entry.linkID.flatMap { pendingLinkedProjectStates[$0] } == nil
    }
    func linkedProjectStateConnectionHint(_ entry: CompanionProjectEntry) -> String? {
        guard linkedProjectStateSource(entry, connectedOnly: true) == nil,
              let source = linkedProjectStateSource(entry) else { return nil }
        return "Connect \(source.host.name) for shared changes."
    }
    func setLinkedProject(_ entry: CompanionProjectEntry, pinned: Bool) async {
        await changeLinkedProjectState(entry, change: { $0.with(pinned: pinned) }) { [service] target, id in
            try await service.setProject(target, pinned: pinned, clientCommandID: id)
        }
    }
    func setLinkedProject(_ entry: CompanionProjectEntry, inactive: Bool) async {
        await changeLinkedProjectState(entry, change: { $0.with(inactive: inactive) }) { [service] target, id in
            try await service.setProject(target, inactive: inactive, clientCommandID: id)
        }
    }
    private func changeLinkedProjectState(_ entry: CompanionProjectEntry,
                                          change: (CompanionProjectState) -> CompanionProjectState,
                                          send: (CompanionProjectTarget, String) async throws -> CompanionProjectState) async {
        guard !isShutDown, let link = entry.linkID, let currentEntry = projectEntry(containing: entry.id), currentEntry.linkID == link,
              let current = linkedProjectState(currentEntry), pendingLinkedProjectStates[link] == nil else { return }
        guard let source = linkedProjectStateSource(currentEntry, connectedOnly: true) else {
            notices[.projectState] = linkedProjectStateConnectionHint(currentEntry)
            return
        }
        let epoch = source.host.controlEpoch
        let snapshotRevision = source.host.projectStateRevision
        let previousSource = linkedProjectStateSources[link]
        linkedProjectStateSources[link] = source.id
        pendingLinkedProjectStates[link] = change(current)
        notices[.projectState] = nil
        defer { pendingLinkedProjectStates[link] = nil }
        do {
            let confirmed = try await send(source.id, UUID().uuidString)
            guard !isShutDown, projectEntry(containing: source.id)?.linkID == link,
                  let index = hosts.firstIndex(where: { $0.id == source.host.id && $0.controlEpoch == epoch
                      && $0.projectStateRevision == snapshotRevision }) else { return }
            // This receipt acknowledges one receiving desktop, not propagation to offline copies.
            // A snapshot applied during the request keeps its newer state instead.
            hosts[index].projectState?[source.project.id] = confirmed
        } catch {
            guard !isShutDown, projectEntry(containing: source.id)?.linkID == link,
                  hosts.contains(where: { $0.id == source.host.id && $0.controlEpoch == epoch }) else { return }
            linkedProjectStateSources[link] = previousSource
            notices[.projectState] = error.localizedDescription
        }
    }
    /// Pins or unpins a project on its desktop: shown at once, then confirmed by the desktop.
    func setProject(_ project: CompanionProjectTarget, pinned: Bool) async {
        if let entry = projectEntry(containing: project), linkedProjectState(entry) != nil {
            await setLinkedProject(entry, pinned: pinned); return
        }
        await changeProjectState(project, to: { $0.with(pinned: pinned) }) { [service] id in
            try await service.setProject(project, pinned: pinned, clientCommandID: id)
        }
    }
    /// Marks a project inactive or active on its desktop. Marking active counts as activity there.
    func setProject(_ project: CompanionProjectTarget, inactive: Bool) async {
        if let entry = projectEntry(containing: project), linkedProjectState(entry) != nil {
            await setLinkedProject(entry, inactive: inactive); return
        }
        await changeProjectState(project, to: { $0.with(inactive: inactive) }) { [service] id in
            try await service.setProject(project, inactive: inactive, clientCommandID: id)
        }
    }
    private func changeProjectState(_ project: CompanionProjectTarget, to change: (CompanionProjectState) -> CompanionProjectState,
                                    send: (String) async throws -> CompanionProjectState) async {
        // One change at a time, as for a linked group: overlapping answers could undo a newer change.
        guard let current = sharedProjectState(project), pendingProjectStates[project] == nil else { return }
        guard host(for: .init(hostID: project.hostID, projectID: project.projectID, agentID: ""))?.connection.canOperate == true else {
            notices[.projectState] = "Reconnect to your computer to change this project."
            return
        }
        notices[.projectState] = nil
        let snapshotRevision = hosts.first { $0.id == project.hostID }?.projectStateRevision
        pendingProjectStates[project] = change(current)
        defer { pendingProjectStates[project] = nil }
        do {
            let confirmed = try await send(UUID().uuidString)
            if let index = hosts.firstIndex(where: { $0.id == project.hostID && $0.projectStateRevision == snapshotRevision }), hosts[index].projectState != nil {
                hosts[index].projectState?[project.projectID] = confirmed
            }
        } catch {
            notices[.projectState] = error.localizedDescription
        }
    }

    func removeQueuedMessage(_ messageID: String, target: CompanionTarget) async {
        guard canOperate(target), !pendingCommands.contains(target), agent(for: target)?.capabilities.contains(.removeQueued) == true,
              conversation(for: target).items.contains(where: {
                  if case .message(let message) = $0 { return message.id == messageID && message.queueState == .queued }; return false
              }) else { return }
        guard let commandOwner = reserveCommand(target) else { return }
        defer { releaseCommand(target, owner: commandOwner) }
        do {
            let removed = try await service.removeQueued(messageID, target: target, clientCommandID: UUID().uuidString)
            guard ownsCommand(target, owner: commandOwner) else { return }
            if removed {
                var items = conversation(for: target).items
                for index in items.indices {
                    if case .message(var message) = items[index], message.id == messageID, message.queueState == .queued {
                        message.queueState = .removed; items[index] = .message(message)
                    }
                }
                conversations[target, default: .init()].items = items
            } else {
                notices[.operation(target)] = "This message has already left the computer queue. Refreshing its status."
                await load(target, force: true)
            }
        } catch {
            guard ownsCommand(target, owner: commandOwner) else { return }
            fail(error, for: target)
            if case CompanionServiceError.rejected = error {} else {
                conversations[target, default: .init()].requiresResync = true
            }
        }
    }
    func dismissError(for target: CompanionTarget) { notices[.operation(target)] = nil; wrongMachines[target] = nil }

    /// Shows a command's failure on the agent's chat, keeping a `wrong_machine` refusal's other machine.
    private func fail(_ error: Error, for target: CompanionTarget) {
        notices[.operation(target)] = error.localizedDescription
        if case CompanionServiceError.wrongMachine(let refusal) = error { wrongMachines[target] = refusal }
        else { wrongMachines[target] = nil }
    }
    /// The agent on another machine that the error showing on this chat says to use instead.
    func otherMachineTarget(for target: CompanionTarget) -> CompanionTarget? {
        guard notices[.operation(target)] != nil, let other = wrongMachines[target]?.target, agent(for: other) != nil else { return nil }
        return other
    }
    /// Opens the agent on the machine a `wrong_machine` refusal named. Nothing is sent there.
    func openOnOtherMachine(from target: CompanionTarget) {
        guard let other = otherMachineTarget(for: target) else { return }
        dismissError(for: target)
        selection = other
    }

    func apply(_ event: CompanionEvent) {
        #if canImport(Darwin)
        let detailedStart = CompanionDetailedPerformance.begin(); defer { CompanionDetailedPerformance.applied(event, since: detailedStart) }
        let performanceStart = CompanionPerformance.begin(); defer { CompanionPerformance.applied(event, since: performanceStart) }
        #endif
        guard !isShutDown else { return }
        switch event {
        case .textDelta(let target, let id, _, _, _):
            narrowConversationUpdate = (target, .delta(id), conversations[target]?.lastMessageEntry(withID: id))
        case .streamFinished(let target, let id, _, _):
            narrowConversationUpdate = (target, .finished(id), nil)
        default: break
        }
        defer { narrowConversationUpdate = nil }
        AnnexTelemetry.shared.measurePerformance(.storeApply) {
            let assistant: (CompanionTarget, String)? = switch event {
            case .upsert(let target, .message(let message), _, _) where message.role == .assistant: (target, message.id)
            case .textDelta(let target, let id, _, _, _), .streamFinished(let target, let id, _, _): (target, id)
            default: nil
            }
            let tool: (CompanionTarget, String)? = switch event {
            case .upsert(let target, .tool(let tool), _, _): (target, tool.id)
            default: nil
            }
            let previousRevision = (assistant ?? tool).flatMap { conversations[$0.0]?.itemsRevision }
            let statToolChange: CompanionTarget? = {
                guard case .upsert(let target, .tool(let incoming), _, _) = event,
                      Self.fileStatToolChanged(previous: conversations[target]?.tool(withID: incoming.id), incoming: incoming) else { return nil }
                return target
            }()
            let selectedHostBefore: CompanionHost?? = if case .hosts = event { .some(selection.flatMap(host(for:))) } else { nil }
            applyEvent(event)
            if let target = statToolChange { advanceFileStats(for: target) }
            if case .some(let before) = selectedHostBefore, let after = selection.flatMap(host(for:)),
               (after.canReadHistory && before?.canReadHistory != true) || (after.connection.canOperate && before?.connection.canOperate != true) {
                reloadSelectionIfStale()
            }
            switch event {
            case .hosts, .upsert(_, .approval, _, _), .upsert(_, .question, _, _):
                reconcileDecisionNotices()
            default: break
            }
            if let (target, id) = assistant {
                timelineProjections[target]?.updateAssistant(id, previousRevision: previousRevision, conversation: conversation(for: target))
            }
            if let (target, id) = tool {
                timelineProjections[target]?.updateTool(id, previousRevision: previousRevision, conversation: conversation(for: target))
            }
            switch event {
            case .timeline(let target, _, _, _, _, _), .upsert(let target, _, _, _), .textDelta(let target, _, _, _, _), .streamFinished(let target, _, _, _):
                timelineProjections[target]?.discardIfStale(revision: conversation(for: target).itemsRevision)
            case .hosts(let hosts):
                let hostIDs = Set(hosts.map(\.id))
                timelineProjections = timelineProjections.filter { hostIDs.contains($0.key.hostID) && conversations[$0.key] != nil }
                readingBookmarks = readingBookmarks.filter { hostIDs.contains($0.key.hostID) && conversations[$0.key] != nil }
            case .resyncRequired, .helperStartWarning, .agentArtifact: break
            }
        }
    }
    private func applyEvent(_ event: CompanionEvent) {
        switch event {
        case .agentArtifact(let hostID, let change):
            for (scope, observer) in artifactObservers.values where scope.target.hostID == hostID
                && scope.target.agentID == change.agentId && scope.target.projectID == change.projectId
                && agentArtifactScope(for: scope.target) == scope {
                observer.yield(change)
            }
        case .helperStartWarning(let warning): notices.set(CompanionNotice(warning), for: .helperStartWarning)
        case .hosts(let incoming):
            if !hasReceivedHostReport { hasReceivedHostReport = true }
            reconcileAccessDefaults(in: incoming)
            for host in incoming {
                if let previous = hosts.first(where: { $0.id == host.id }) {
                    let oldAgents = Dictionary(previous.allAgents.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
                    for agent in host.allAgents where !agent.isQuick {
                        guard let old = oldAgents[agent.id] else { continue }
                        let dispatcherModelsChanged = agent.isDispatcher &&
                            (host.dispatcherSettings?.models != previous.dispatcherSettings?.models ||
                             host.dispatcherSettings?.behavior != previous.dispatcherSettings?.behavior ||
                             host.dispatcherSettings?.notHonored != previous.dispatcherSettings?.notHonored)
                        if agent.savedModel != old.savedModel || agent.orchestrator != old.orchestrator || dispatcherModelsChanged {
                            settingsRevisions[agent.id] = UUID()
                        }
                    }
                }
                if let oldEpoch = hosts.first(where: { $0.id == host.id })?.controlEpoch, host.controlEpoch != oldEpoch {
                    let prefix = "\(host.id):"
                    grantAnswerAttempts = grantAnswerAttempts.filter { !$0.key.hasPrefix(prefix) }
                    notices.removeAll { key, _ in if case .grantAnswer(let slot) = key { slot.hasPrefix(prefix) } else { false } }
                    notices[.appUpdate(hostID: host.id)] = nil
                    // A new epoch resolves the retired stop through its current catalog.
                    retiredSleepConfirmations.formUnion(confirmedSleepCommands.keys.filter { $0.hostID == host.id })
                    confirmedSleepCommands = confirmedSleepCommands.filter { $0.key.hostID != host.id }
                }
                let previous = hosts.first { $0.id == host.id }
                if previous?.controlEpoch != host.controlEpoch || !host.canControl {
                    if appUpdateCheckAttempts[host.id] != nil { appUpdateCheckAttempts[host.id] = nil }
                    if appUpdateChecksAlreadyRunning[host.id] != nil { appUpdateChecksAlreadyRunning[host.id] = nil }
                    notices[.appUpdateCheck(hostID: host.id)] = nil
                } else if let revision = appUpdateChecksAlreadyRunning[host.id],
                          revision != host.appUpdateRevision || previous?.connection != host.connection {
                    clearAlreadyCheckingAppUpdate(hostID: host.id)
                }
            }
            let incomingIDs = Set(incoming.map(\.id))
            if appUpdateCheckAttempts.keys.contains(where: { !incomingIDs.contains($0) }) {
                appUpdateCheckAttempts = appUpdateCheckAttempts.filter { incomingIDs.contains($0.key) }
            }
            if appUpdateChecksAlreadyRunning.keys.contains(where: { !incomingIDs.contains($0) }) {
                appUpdateChecksAlreadyRunning = appUpdateChecksAlreadyRunning.filter { incomingIDs.contains($0.key) }
            }
            notices.removeAll { key, _ in if case .appUpdateCheck(let hostID) = key { !incomingIDs.contains(hostID) } else { false } }
            reconcileAppUpdateAttempts(in: incoming)
            for host in incoming where !host.connection.canOperate
                && self.hosts.first(where: { $0.id == host.id })?.connection.canOperate == true {
                approvalConnectionGenerations[host.id, default: 0] += 1
            }
            for host in incoming where !host.connection.canOperate {
                // History can publish a catalog before the socket is connected. That report
                // does not invalidate its own read; only losing a connection that could serve history does.
                if !host.canReadHistory, self.hosts.first(where: { $0.id == host.id })?.canReadHistory == true {
                    retireHistoryLoads(hostID: host.id, includeStartupReads: true)
                }
                fullReviews = fullReviews.filter { $0.key.hostID != host.id }
                fetchedReviews = fetchedReviews.filter { $0.key.hostID != host.id }
                removeFullReviewNotices { $0.hostID == host.id }
            }
            consumedHelperRequests.prune(at: clock.now())
            let hosts = incoming.map { host in
                var host = host
                if host.dispatcher == nil, !host.connection.canOperate {
                    host.dispatcher = self.hosts.first { $0.id == host.id }?.dispatcher
                }
                if !consumedHelperRequests.isEmpty {
                    host.helperRequests.removeAll { consumedHelperRequests.contains($0.requestKey) }
                }
                return host
            }
            clearRemovedChats(in: hosts)
            self.hosts = hosts
            let linkSources = hosts.filter { $0.canControl && $0.projectLinks != nil }
            let connectedLinkSources = linkSources.filter { $0.connection.canOperate }
            let eligibleLinkSources = connectedLinkSources.isEmpty ? linkSources : connectedLinkSources
            if !eligibleLinkSources.contains(where: { $0.id == projectLinksSourceID }) {
                projectLinksSourceID = eligibleLinkSources.first?.id
            }
            let currentLinks = Set(projectEntries.compactMap(\.linkID))
            if linkedProjectStateSources.keys.contains(where: { !currentLinks.contains($0) }) {
                linkedProjectStateSources = linkedProjectStateSources.filter { currentLinks.contains($0.key) }
            }
            for target in sleepRequests {
                guard confirmedSleepCommands[target] == nil else { continue }
                guard let host = host(for: target), host.connection.canOperate else { continue }
                let sleeping: Bool?
                sleeping = agent(for: target)?.isSleepingOnDesktop
                if sleeping == true {
                    sleepRequests.remove(target); notices[.operation(target)] = nil
                    retiredSleepConfirmations.remove(target)
                } else if sleeping == false, host.controlEpoch?.isEmpty == false,
                          retiredSleepConfirmations.remove(target) != nil {
                    sleepRequests.remove(target)
                    notices[.operation(target)] = "Sleep didn't complete; check the computer."
                }
            }
        case .timeline(let target, let incoming, let sequence, let reset, let sessionID, _):
            let previousItems = conversation(for: target).items
            let previousSessionID = conversation(for: target).sessionID
            // Only a known -> different known session change counts as a wake session transition; an initial
            // nil -> known snapshot on an already-running chat must not enable untagged text echo suppression.
            let sessionChanged = previousSessionID != nil && sessionID != nil && previousSessionID != sessionID
            let replacesTimeline = reset || previousSessionID != sessionID
            if replacesTimeline { clearFullReviews(target) }
            if !reset, let previous = conversation(for: target).lastSequence, sequence < previous { return }
            let published = replacesTimeline ? incoming : conversation(for: target).keepingEarlier(incoming, sequence: sequence)
            let items = Self.carryingLocalImages(published, from: previousItems)
            let commandIDs = Set(items.compactMap { item -> String? in
                if case .message(let message) = item { return message.clientCommandID }; return nil
            })
            // Only newly arrived untagged messages (absent from the previous timeline) can satisfy a waking-send echo,
            // and each echo consumes at most one local send (1-to-1).
            var consumedEchoIDs = Set(previousItems.map(\.id))
            let local = previousItems.filter { item in
                guard case .message(let message) = item, let commandID = message.clientCommandID else { return false }
                guard message.delivery != .confirmed && !commandIDs.contains(commandID) else { return false }
                if canMatchUntaggedEcho(message, target: target, sessionChanged: sessionChanged),
                   let matchedID = Self.echoMatchID(for: message, in: items, excluding: consumedEchoIDs) {
                    consumedEchoIDs.insert(matchedID)
                    return false
                }
                return true
            }
            let previous = Dictionary(previousItems.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
            let merged = items.map { item -> CompanionTimelineItem in
                guard let old = previous[item.id] else { return item }
                if case .approval(let incoming) = item, incoming.resolution == .pending,
                   case .approval(let existing) = old, existing.resolution != .pending { return old }
                if case .question(let incoming) = item, incoming.resolution == .pending,
                   case .question(let existing) = old, existing.resolution != .pending { return old }
                if case .message(var incoming) = item, case .message(let existing) = old, !reset {
                    if existing.queueState == .removed, incoming.queueState == .queued {
                        incoming.queueState = .removed
                        return .message(incoming)
                    }
                    if case .deliveryUnknown(let existingDurable) = existing.queueState {
                        if case .deliveryUnknown(let incomingDurable) = incoming.queueState, !existingDurable && incomingDurable {
                            return .message(incoming)
                        }
                        incoming.queueState = existing.queueState
                        return .message(incoming)
                    }
                }
                return item
            }
            let finalItems = merged + local
            // Usage, turn and session events republish the same rows. Writing them again would give the chat a new
            // `itemsRevision` and rebuild its whole transcript. Text that differs only in Unicode composition counts as the same.
            if replacesTimeline || finalItems != previousItems {
                // Same-session incremental reconciliations that continue the existing list (such as
                // `turn_ended` flipping `isStreaming` to false) must not bump `historyRevision`, which
                // is reserved for reloads, session changes, resets, or structural list replacements.
                let continuesSameList = !replacesTimeline
                    && !previousItems.isEmpty
                    && finalItems.count >= previousItems.count
                    && zip(previousItems, finalItems).allSatisfy { $0.id == $1.id }
                conversations[target, default: .init()].items = finalItems
                reconcileFileStatsAfterHistory(previousItems, target: target,
                    replacement: replacesTimeline || Self.replacesFileStatContent(previousItems, with: finalItems))
                if !continuesSameList {
                    conversations[target, default: .init()].historyRevision = UUID()
                }
            }
            if replacesTimeline {
                // Where the last transcript's older pages were says nothing of this one's.
                var current = conversations[target, default: .init()]
                current.hasEarlierMessages = false; current.nextBeforeSequence = nil
                current.earlierLoad = nil; current.earlierError = nil
                current.earlierRows = [:]; current.completedRows = [:]
                conversations[target] = current
            }
            refreshHomeDecisionItems(finalItems, for: target)
            conversations[target, default: .init()].lastSequence = sequence
            conversations[target, default: .init()].sessionID = sessionID
            reconcileDecisionNotices(authoritativeTarget: replacesTimeline ? target : nil)
        case .resyncRequired(let hostID):
            // Startup resync can arrive after a cold read begins, even after a connected
            // report. That read is already fetching authoritative history; keep its owner.
            retireHistoryLoads(hostID: hostID, includeStartupReads: false)
            clearAlreadyCheckingAppUpdate(hostID: hostID)
            fullReviews = fullReviews.filter { $0.key.hostID != hostID }
            fetchedReviews = fetchedReviews.filter { $0.key.hostID != hostID }
            removeFullReviewNotices { $0.hostID == hostID }
            for target in conversations.keys where target.hostID == hostID {
                conversations[target]?.requiresResync = true
            }
        case .upsert(let target, let item, let sequence, _):
            guard accept(sequence, for: target), conversations[target]?.predatesCompletion(ofRow: item.id, sequence) != true else { return }
            let replacedMessage: Bool
            if case .message(let message) = item {
                replacedMessage = Self.replacesFileStatContent(conversation(for: target).messages(withID: message.id), with: [item])
            } else { replacedMessage = false }
            upsert(item, target: target)
            if replacedMessage { advanceFileStats(for: target) }
        case .textDelta(let target, let messageID, let text, let sequence, _):
            guard accept(sequence, for: target),
                  conversations[target]?.predatesCompletion(ofRow: CompanionTimelineItem.messagePrefix + messageID, sequence) != true else { return }
            conversations[target, default: .init()].appendTextDelta(messageID: messageID, text: text)
        case .streamFinished(let target, let messageID, let sequence, _):
            guard accept(sequence, for: target) else { return }
            conversations[target]?.finishStream(messageID: messageID)
        }
    }

    /// Clears the full-review notices of every chat `matches` picks.
    private func removeFullReviewNotices(_ matches: (CompanionTarget) -> Bool) {
        notices.removeAll { key, _ in
            switch key {
            case .fullReview(let target, _), .fullReviewFetch(let target, _): matches(target)
            default: false
            }
        }
    }

    private func reconcileDecisionNotices(authoritativeTarget: CompanionTarget? = nil) {
        var settled: Set<CompanionDecisionNotice.ID> = []
        for notice in notices.notices(where: { if case .notSent = $0 { true } else { false } }).compactMap(\.decision) {
            guard let host = hosts.first(where: { $0.id == notice.hostID }) else { settled.insert(notice.id); continue }
            let pending: Bool = {
                guard notice.epoch == host.controlEpoch else { return false }
                switch notice.action {
                case .grant(let id, let epoch):
                    return !host.connection.canOperate || host.grantRequests.contains {
                        $0.id == id && $0.controlEpoch == epoch && !$0.isExpired(at: clock.now())
                    }
                case .helper(let id):
                    return !host.connection.canOperate || host.helperRequests.contains { $0.id == id && !$0.isExpired(at: clock.now()) }
                case .requestUpdate:
                    return !host.connection.canOperate || (host.canControl && host.appUpdate?.canRequest == true)
                case .cancelUpdate(let id):
                    return !host.connection.canOperate || (host.canControl && id != nil
                        && host.appUpdate?.request?.requestId == id && host.appUpdate?.request?.canCancel == true)
                case .approval(let id), .question(let id):
                    guard let target = notice.target else { return false }
                    let conversation = conversation(for: target)
                    if let session = notice.sessionID, session != conversation.sessionID { return false }
                    for item in conversation.items {
                        switch (notice.action, item) {
                        case (.approval, .approval(let approval)) where approval.id == id: return approval.resolution == .pending
                        case (.question, .question(let question)) where question.id == id: return question.resolution == .pending
                        default: break
                        }
                    }
                    return authoritativeTarget != target
                }
            }()
            if !pending { settled.insert(notice.id) }
        }
        for id in settled { notices[.notSent(id)] = nil }
    }

    /// "Forget computer": drops what this device was still holding to send to that computer (typed drafts, picked
    /// images and sends not yet confirmed), with the errors and locks that went with them. Only the explicit Forget
    /// calls this: a computer that merely drops out of a report, and "End session pairing", keep their drafts.
    func discardUnsent(hostID: String) {
        func keeping<Value>(_ values: [CompanionTarget: Value]) -> [CompanionTarget: Value] {
            values.filter { $0.key.hostID != hostID }
        }
        func keeping(_ targets: Set<CompanionTarget>) -> Set<CompanionTarget> { targets.filter { $0.hostID != hostID } }

        // Uploaded-image ids are keyed by the phone's own image ids, so collect those before their owners go.
        var imageIDs = Set(attachmentDrafts.filter { $0.key.hostID == hostID }.values.flatMap { $0.map(\.id) })
        for target in conversations.keys where target.hostID == hostID {
            for case .message(let message) in conversations[target]?.items ?? [] { imageIDs.formUnion(message.images.map(\.id)) }
        }
        uploadedAttachmentIDs = uploadedAttachmentIDs.filter { !imageIDs.contains($0.key) }
        sendRequests = sendRequests.filter { $0.value.target.hostID != hostID }

        drafts = keeping(drafts)
        flushDrafts()
        attachmentDrafts = keeping(attachmentDrafts)

        let slotPrefixes = ["\(hostID):", "start:\(hostID):", "dispose:\(hostID):"]
        func isThisHost(_ slot: String) -> Bool { slotPrefixes.contains { slot.hasPrefix($0) } }
        notices.removeAll { key, _ in
            switch key {
            case .operation(let target): target.hostID == hostID
            case .dispatcher(let host), .dispatcherReset(let host), .appUpdate(let host), .appUpdateCheck(let host): host == hostID
            case .helperAnswer(let slot), .grantAnswer(let slot): isThisHost(slot)
            default: false
            }
        }
        wrongMachines = keeping(wrongMachines)
        imagesRefused = keeping(imagesRefused)

        // Removing a command's lease also stops a send still in flight from putting its draft back.
        pendingCommandOwners = keeping(pendingCommandOwners)
        approvalResponseOwners = keeping(approvalResponseOwners)
        settingsMutationOwners = keeping(settingsMutationOwners)
        providerV2Flows = keeping(providerV2Flows)
        sleepRequests = keeping(sleepRequests)
        sleepRefreshes = keeping(sleepRefreshes)
        confirmedSleepCommands = keeping(confirmedSleepCommands)
        retiredSleepConfirmations = keeping(retiredSleepConfirmations)
        dispatcherRecoveryPreparing = keeping(dispatcherRecoveryPreparing)
        dispatcherRecoveryUnknown = keeping(dispatcherRecoveryUnknown)
        // An unanswered start or create holds its prompt, and would block starting one on every other computer.
        if uncertainSpawnRequest?.project.hostID == hostID { acknowledgeReviewedSpawn() }
        if uncertainCreateRequest?.project.hostID == hostID { acknowledgeReviewedCreate() }
        // Reviewed requests hold the command they were about.
        fullReviews = keeping(fullReviews)
        fetchedReviews = keeping(fetchedReviews)
        removeFullReviewNotices { $0.hostID == hostID }
        transcriptExpansions = transcriptExpansions.filter { $0.key.target.hostID != hostID }
        helperRequestsInFlight = helperRequestsInFlight.filter { !isThisHost($0) }
        consumedHelperRequests.remove(hostID: hostID)
        grantRequestsInFlight = grantRequestsInFlight.filter { !isThisHost($0) }
        dispatcherHelperPermissionsInFlight = dispatcherHelperPermissionsInFlight.filter { !isThisHost($0) }
        grantAnswerAttempts = grantAnswerAttempts.filter { !isThisHost($0.key) }
        appUpdateInFlight.remove(hostID)
        appUpdateChecksInFlight.remove(hostID)
        appUpdateCheckAttempts[hostID] = nil
        appUpdateChecksAlreadyRunning[hostID] = nil
        dispatcherSwitching.remove(hostID)
        dispatcherResetting.remove(hostID)
    }

    /// Compare listed identities once per host. Status broadcasts never scan every cached conversation,
    /// and a conversation opened before its agent is listed cannot be mistaken for a deletion.
    private func clearRemovedChats(in incoming: [CompanionHost]) {
        let byID = Dictionary(uniqueKeysWithValues: incoming.map { ($0.id, $0) })
        let removedHosts = Set(hosts.map(\.id)).subtracting(byID.keys)
        var gone: Set<CompanionTarget> = []
        if !removedHosts.isEmpty {
            pendingPolicyUpdates = pendingPolicyUpdates.filter { !removedHosts.contains($0.key.hostID) }
            pendingRemoteWorkflows = pendingRemoteWorkflows.filter { !removedHosts.contains($0.key.hostID) }
            remoteWorkflowOwners = remoteWorkflowOwners.filter { !removedHosts.contains($0.key.hostID) }
            gone.formUnion(conversations.keys.filter { removedHosts.contains($0.hostID) })
            gone.formUnion(pendingCommands.filter { removedHosts.contains($0.hostID) })
            gone.formUnion(settingsRevisions.keys.filter { removedHosts.contains($0.hostID) })
        }
        for previous in hosts {
            guard let current = byID[previous.id] else { continue }
            let listed = Set(current.allAgents.map(\.id))
            for agent in previous.allAgents where !listed.contains(agent.id) {
                if previous.isDispatcher(agent.id) {
                    if current.dispatcher?.enabled == false ||
                        current.dispatcher?.liveAgent != nil || (current.dispatcher == nil && current.hasLoadedCatalog) {
                        gone.insert(agent.id)
                    }
                } else if current.hasLoadedCatalog && !agent.isQuick && !pendingCommands.contains(agent.id) {
                    // Quick catalogs expire after exit; retaining their cached chat matches existing behaviour.
                    // An in-flight command can also outlive a catalog read started before the agent existed.
                    gone.insert(agent.id)
                }
            }
        }
        let removedHostTargets = hosts.filter { removedHosts.contains($0.id) }.flatMap { $0.allAgents.map(\.id) }
        for target in gone.union(removedHostTargets) {
            approvalScopeGenerations[target, default: 0] += 1
        }
        for target in gone {
            approvalAttempts[target] = nil
            approvalResponseOwners[target] = nil
            conversations[target] = nil; historyGenerations[target] = nil; pendingCommandOwners[target] = nil
            settingsMutationOwners[target] = nil
            if homeDecisionItems[target] != nil { homeDecisionItems[target] = nil }
            sleepRequests.remove(target); sleepRefreshes.remove(target)
            confirmedSleepCommands[target] = nil
            retiredSleepConfirmations.remove(target)
            // A reconnect/catalog omission cannot erase an unresolved v2 action.
            if providerV2Flows[target]?.blocksMutations != true { providerV2Flows[target] = nil }
            settingsRevisions[target] = nil
        }
    }

    /// Native completion belongs only to this attempt's exact submitting presentation.
    private func ownsApprovalResponse(_ owner: CompanionDecisionPresentation) -> Bool {
        guard !isShutDown, let attemptID = owner.attemptID else { return false }
        return ownsCommand(owner.target, owner: attemptID)
            && approvalResponseOwners[owner.target] == attemptID
            && approvalAttemptID(owner.decision.id, target: owner.target) == attemptID
            && currentDecision(for: owner) == owner.decision
    }

    private func accept(_ sequence: Int?, for target: CompanionTarget) -> Bool {
        guard let sequence else { return true }
        if let previous = conversation(for: target).lastSequence, sequence <= previous { return false }
        conversations[target, default: .init()].lastSequence = sequence
        return true
    }

    private static func isPendingUntaggedEchoDelivery(_ delivery: CompanionMessage.Delivery) -> Bool {
        switch delivery {
        case .sending, .uploading, .accepted, .uncertain: true
        case .confirmed, .failed: false
        }
    }

    private func canMatchUntaggedEcho(_ local: CompanionMessage, target: CompanionTarget, sessionChanged: Bool) -> Bool {
        guard local.role == .user, let commandID = local.clientCommandID,
              Self.isPendingUntaggedEchoDelivery(local.delivery) else { return false }
        if sessionChanged { return true }
        if sendRequests[commandID]?.wakeChoice != nil { return true }
        if let status = agent(for: target)?.status, [.sleeping, .stopped, .starting].contains(status) { return true }
        return false
    }

    /// A message that wakes a sleeping agent starts its session, and the desktop's copy of it carries no
    /// client command id. That copy, same text and no id, stands in for the phone's unconfirmed one —
    /// only for a pending (non-confirmed, non-failed) send and only against newly arrived, unconsumed echoes.
    static func echoMatchID(for local: CompanionMessage, in items: [CompanionTimelineItem],
                            excluding excludedIDs: Set<String> = []) -> String? {
        guard local.role == .user, local.clientCommandID != nil,
              Self.isPendingUntaggedEchoDelivery(local.delivery) else { return nil }
        return items.first { item in
            guard !excludedIDs.contains(item.id), case .message(let incoming) = item else { return false }
            return incoming.role == .user && incoming.clientCommandID == nil && incoming.id != local.id
                && incoming.text == local.text && incoming.images.count == local.images.count
        }?.id
    }

    static func echoes(_ local: CompanionMessage, in items: [CompanionTimelineItem],
                       excluding excludedIDs: Set<String> = []) -> Bool {
        echoMatchID(for: local, in: items, excluding: excludedIDs) != nil
    }

    /// The desktop's echo replaces the phone's bubble. Each image keeps the phone's copy, so it still shows
    /// when the desktop's Rich chat content is off, and without a fetch when it's on. Matched by command id, then message id.
    static func carryingLocalImages(_ items: [CompanionTimelineItem], from previous: [CompanionTimelineItem]) -> [CompanionTimelineItem] {
        var byCommand: [String: [CompanionMessageImage]] = [:]
        var byMessage: [String: [CompanionMessageImage]] = [:]
        for case .message(let message) in previous where message.images.contains(where: { $0.local != nil }) {
            if let commandID = message.clientCommandID { byCommand[commandID] = message.images }
            byMessage[message.id] = message.images
        }
        guard !byMessage.isEmpty else { return items }
        return items.map { item in
            guard case .message(var message) = item, message.role == .user, !message.images.isEmpty,
                  let local = message.clientCommandID.flatMap({ byCommand[$0] }) ?? byMessage[message.id] else { return item }
            for index in message.images.indices where message.images[index].local == nil && index < local.count {
                message.images[index].local = local[index].local
                message.images[index].mimeType = message.images[index].mimeType ?? local[index].mimeType
            }
            return .message(message)
        }
    }

    private func upsert(_ incoming: CompanionTimelineItem, target: CompanionTarget) {
        // Assistant text cannot reconcile optimistic user sends or carry phone-local images. Mutate in place,
        // avoiding a full-array copy and scans of unrelated history for every chunk.
        if case .message(let message) = incoming, message.role == .assistant {
            // Replacing or appending an assistant message leaves the activity line and decisions as they were.
            if conversations[target]?.lastRole(ofMessage: message.id).map({ $0 == .assistant }) != false {
                narrowConversationUpdate = (target, .reply(message.id, streaming: message.isStreaming),
                                            conversations[target]?.lastMessageEntry(withID: message.id))
            }
            conversations[target, default: .init()].upsertAssistant(message)
            narrowConversationUpdate = nil
            return
        }
        if case .tool(let tool) = incoming {
            narrowConversationUpdate = (target, .tool(tool), nil)
            conversations[target, default: .init()].upsertTool(tool)
            narrowConversationUpdate = nil
            return
        }
        var items = conversation(for: target).items
        CompanionStreamWork.record?(.historyItemsRead(items.count))
        let item = Self.carryingLocalImages([incoming], from: items)[0]
        let isNewItem = !items.contains { $0.id == item.id }
        if isNewItem, case .message(let incoming) = item, incoming.role == .user, incoming.clientCommandID == nil {
            if let matchIndex = items.firstIndex(where: { existing in
                guard case .message(let local) = existing,
                      canMatchUntaggedEcho(local, target: target, sessionChanged: false) else { return false }
                return Self.echoes(local, in: [item])
            }) {
                items.remove(at: matchIndex)
            }
        }
        // Reconcile optimistic sends using the server-echoed client command ID.
        if case .message(let incoming) = item, let commandID = incoming.clientCommandID {
            items.removeAll { item in
                guard case .message(let message) = item else { return false }
                return message.clientCommandID == commandID && message.id != incoming.id
            }
        }
        if let index = items.firstIndex(where: { $0.id == item.id }) { items[index] = item }
        else { items.append(item) }
        conversations[target, default: .init()].items = items
        switch incoming {
        case .approval, .question: refreshHomeDecisionItems(items, for: target)
        default: break
        }
    }

    private func refreshHomeDecisionItems(_ items: [CompanionTimelineItem], for target: CompanionTarget) {
        let decisions = items.filter { item in
            switch item { case .approval, .question: true; default: false }
        }
        if decisions.isEmpty {
            if homeDecisionItems[target] != nil { homeDecisionItems[target] = nil }
        } else if homeDecisionItems[target] != decisions {
            homeDecisionItems[target] = decisions
        } else if !CompanionConversationState.sameDecisionText(homeDecisionItems[target] ?? [], decisions) {
            // `@Observable` skips notifications for canonically equal values (Refs #1287).
            withMutation(keyPath: \.homeDecisionItems) { homeDecisionItems[target] = decisions }
        }
    }

    private func updateDelivery(_ commandID: String, target: CompanionTarget, delivery: CompanionMessage.Delivery) {
        var items = conversation(for: target).items
        for index in items.indices {
            if case .message(var message) = items[index], message.clientCommandID == commandID, message.delivery != .confirmed {
                message.delivery = delivery
                items[index] = .message(message)
            }
        }
        conversations[target, default: .init()].items = items
    }
}
