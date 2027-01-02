import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

@MainActor final class CompanionLiveService: CompanionService {
    // Production callbacks capture Runtime weakly; ownership review is enforced by the deinit lint.
    nonisolated deinit {}
    private var transports: [String: any AnnexTransporting] = [:]
    private var registeredTransportIDs: [String: UUID] = [:]
    /// The registration whose pairing voice requests for each host are bound to. Cleared synchronously when a
    /// registration that does not continue that pairing starts registering, before its transport is installed.
    private var voicePairings: [String: AnnexTransportRegistry.Registration] = [:]
    /// Hosts with a pairing in progress (see `beginPairing`): no transport is installed for them until it settles.
    private var pairingHolds: [String: Int] = [:]
    /// Per host, bumped when a pairing starts and when it ends. A registration read from the registry before a
    /// pairing (see `pairingSnapshot`) is stale once its host's generation moves and is refused without teardown.
    private var pairingGenerations: [String: Int] = [:]
    /// The lease of each installed transport. Retiring it refuses every later call through that transport,
    /// including from holders outside `transports` (icon fetcher, archive readers, terminals, suspended work).
    private var transportLeases: [String: CompanionLeasedTransport] = [:]
    /// Rotated whenever voice's binding for a host is retired, so sessions bound before it are refused even if
    /// the same registration stays installed. Value tokens only.
    private var voiceEpochs: [String: UUID] = [:]
    /// Latest per-host admission, independent of foreground/background generations.
    private var registrationIntents: [String: UUID] = [:]
    private var hosts: [String: CompanionHost] = [:]
    private var capabilities: [String: AnnexCapabilities] = [:]
    /// Computers whose capabilities have been read since they connected; a failed read adds nothing.
    private var knownCapabilities: Set<String> = []
    private var projections: [CompanionTarget: CompanionChatProjector] = [:]
    private var projectionOrder: [String: CompanionHostProjectionOrder] = [:]
    private var fullReviews: [CompanionTarget: [String: (reference: CompanionEventReference, digest: String, epoch: String)]] = [:]
    /// Gates connection-scoped reads across disconnects, transport resyncs and desktop epoch changes.
    private var reviewGenerations: [String: UUID] = [:]
    private var readOnly: Set<CompanionTarget> = []
    private var eventTasks: [String: Task<Void, Never>] = [:]
    private var eventGenerations: [String: UUID] = [:]
    private var refreshTasks: [String: Task<Void, Never>] = [:]
    private var refreshAgain: Set<String> = []
    /// Hosts whose pending or running refresh loop needs a full pass (capabilities, catch-up, catalog if needed).
    private var fullRefreshRequested: Set<String> = []
    /// Hosts that require a REST `projects` + `agents` pass even if a WebSocket snapshot was applied earlier (#1210).
    private var catalogRefreshRequired: Set<String> = []
    /// Computers whose scheduled pass hasn't yet decided whether to read the catalog, and whether a snapshot has asked it to (#1253).
    private var catalogReadAsked: [String: Bool] = [:]
    /// The `snapshotRevision` for which `receive("snapshot")` applied a complete catalog (#1210).
    private var completeSnapshotRevision: [String: UUID] = [:]
    /// The `snapshotRevision` already covered by a REST fallback after a pending snapshot stalled past
    /// `pendingSnapshotWaitBound`, so a late-arriving snapshot for that same revision keeps fresher REST rows (#1210).
    private var restFallbackSnapshotRevision: [String: UUID] = [:]
    /// Refresh passes still due to read helper permissions (#1210). A caller's forced refresh can
    /// finish during the next connection's scheduled pass and must retire only its own entry.
    private var helperReadPasses: [String: Set<UUID>] = [:]
    /// Preserves `takeConnectCapabilities()` across a snapshot token bump on the same connection generation (#1210).
    private var pendingConnectCapabilities: [String: (generation: UUID, value: AnnexJSON)] = [:]
    /// Projects that received patched non-lifecycle status events since the last catalog pass (#1210).
    private var dirtyStatusProjects: [String: Set<String>] = [:]
    /// Maximum time `refresh(hostID:)` waits for an already-queued or in-flight WebSocket snapshot to finish
    /// `applyCatalog` before falling back to REST `projects` + `agents` (#1210).
    /// Chosen to be well above normal `<5 ms` icon-reference updates and brief event-queue stalls (so normal
    /// connects/reconnects issue zero redundant REST catalog reads) while staying well below connect/test
    /// timeouts so a stalled icon store or `network:changed` handler cannot deadlock `.connected`.
    nonisolated static let pendingSnapshotWaitBound: Duration = .milliseconds(500)
    /// Waiters suspended in `refresh(hostID:)` until an in-flight/queued WebSocket snapshot finishes `applyCatalog` (#1210).
    private var snapshotWaiters: [String: [UUID: AsyncStream<Void>.Continuation]] = [:]
    /// A status event the cached catalog row already shows (see `patchCatalogStatus`) needs no catalog read for the
    /// status itself. Its other row fields (model, context, title) may still have moved, so patched status keeps a slow
    /// safety refresh: a full pass at most once per `statusRefreshInterval` per host, counted from the last full pass
    /// of any kind. Working helpers send status continuously; re-reading every project's agents every few seconds for
    /// them cost one `projects/:id/agents` read per project per pass (#1094). Structural events, connects, resyncs,
    /// overflow recovery and status the cache can't patch still refresh at once.
    var statusRefreshInterval: Duration = .seconds(30)
    /// Time for the safety cadence and the pending-snapshot wait. Tests drive it rather than wait out real intervals.
    var statusRefreshClock: CompanionRefreshClock = .live
    /// When each host's last full catalog pass began.
    private var lastCatalogPass: [String: ContinuousClock.Instant] = [:]
    /// Waits before each retry of a failed catalog refresh; the last one repeats (#1349).
    nonisolated static let catalogRetryDelays: [Duration] = [.seconds(1), .seconds(3), .seconds(10), .seconds(30)]
    /// Times those retries. Tests drive it rather than wait.
    var catalogRetryClock: AnnexClock = .live
    /// At most one scheduled retry per host. A successful pass or any connection change cancels it.
    private var catalogRetryTasks: [String: Task<Void, Never>] = [:]
    /// Failed passes in a row, for the next delay. Cleared with the retry.
    private var catalogRetryAttempts: [String: Int] = [:]
    private var trailingStatusRefresh: [String: Task<Void, Never>] = [:]
    /// In the background grace window a due safety refresh keeps its place in `trailingStatusRefresh` but doesn't run.
    private var statusRefreshesPaused = false
    /// The last catalog each host applied (projects, agents, quick agents, meta). A status event patches its row here
    /// and re-applies it, so the row comes from the same mapping as a catalog read.
    private var lastCatalog: [String: AnnexJSON] = [:]
    /// Status fields from events, by agent, with the order they arrived in. A catalog read re-applies those that arrived
    /// after it began, so a read already in flight can't put back an older status.
    /// Entity patches are kept the same way, in the same order.
    private var catalogPatches: [String: CompanionCatalogPatches] = [:]
    private var catalogPatchSequence: UInt64 = 0
    private var pendingCatalogRebuilds: Set<String> = []
    /// Renewed each time a host starts synchronizing. A refresh marks history readable only for the token it began
    /// with, so an older pass that finishes after a newer resync cannot reopen chat reads for the newer one.
    private var historyReadTokens: [String: UUID] = [:]
    /// At most one helper-routing label read per host, for the revision it began with. Labels fill in later;
    /// neither the connection gate nor the event drain waits for them.
    private var helperLabelTasks: [String: (revision: String?, token: UUID, task: Task<Void, Never>)] = [:]
    /// At most one membership read and reconcile per host, run after `.connected` is published. A pass that asks while
    /// one runs gets exactly one more after it, so reconciles for a host stay in order.
    private var networkTasks: [String: (token: UUID, again: Bool, task: Task<Void, Never>)] = [:]
    /// At most one event-driven Dispatcher settings read per host. A newer one replaces it and keeps its `force`.
    private var dispatcherSettingsTasks: [String: (token: UUID, force: Bool, task: Task<Void, Never>)] = [:]
    /// Hosts whose next refresh also reconciles every cached chat status: set on each new connection and
    /// resync, since replay resumes from the snapshot and events missed while away never arrive.
    private var needsCatchUp: Set<String> = []

    // Continuing a connection without a snapshot (`wsResume`) and a chat without its history (`chatDelta`).

    /// The last event each host's state includes, and the desktop run it belongs to. Nil while a snapshot is being
    /// applied, so a connection never continues from a half-applied one.
    private var appliedPoints: [String: AnnexResumePoint] = [:]
    /// The latest event applied on arrival rather than queued. It counts once everything queued before it is applied.
    private var unqueuedSequences: [String: Int64] = [:]
    /// Hosts that have the first tier of a two-tier snapshot and wait for the second (`progressiveSnapshot`).
    private var pendingTier2: [String: CompanionPendingTier2] = [:]
    /// Reads the catalog when Tier 2 doesn't come. Normally it follows Tier 1 as soon as the desktop has read the rest.
    nonisolated static let tier2WaitBound: Duration = .seconds(15)
    private var tier2Deadlines: [String: Task<Void, Never>] = [:]
    /// Hosts whose cached catalog began as a Tier 1 with nothing here before it: agents may be missing, so it can't show
    /// that one is gone.
    private var partialCatalogs: Set<String> = []
    /// Hosts subscribed or resynchronized since their last baseline: chat events may have been missed.
    private var awaitsBaseline: Set<String> = []
    /// Renewed at each such break, so a history read that spans one knows it.
    private var chatBreaks: [String: UUID] = [:]
    private var chatBases: [CompanionTarget: CompanionChatBase] = [:]
    /// Catalog work a lost connection interrupted. A snapshot makes it moot; a resumed connection still owes it.
    private var owedCatalogs: Set<String> = []
    private var owedStatusProjects: [String: Set<String>] = [:]
    /// Group projects as last shown, put back when the connection resumes: only a snapshot carries them.
    private var retiredGroupProjects: [String: (groups: [CompanionGroupProject]?, error: String?)] = [:]
    /// Hosts whose next refresh follows a resume, which left nothing to load before connecting.
    private var resumedPasses: Set<String> = []
    /// Hosts that resumed on capabilities the desktop has since changed.
    private var staleCapabilities: Set<String> = []
    private var subscribers: [UUID: AsyncStream<CompanionEvent>.Continuation] = [:]
    private var buffers: [CompanionTarget: [AnnexJSON]] = [:]
    private var bufferHostSequences: [CompanionTarget: [Int64?]] = [:]
    private var historyGenerations: [CompanionTarget: UUID] = [:]
    private var quickCatalog: [String: AnnexJSON] = [:]
    /// The snapshot's Dispatcher record, retained for catalog refreshes; REST catalogs never list it.
    private var dispatcherCatalog: [String: AnnexJSON] = [:]
    /// The Dispatcher's enabled state per host, from capabilities and each `dispatcher:changed`.
    private var dispatcherEnabled: [String: Bool] = [:]
    /// Whether a live Dispatcher voice call is starting or active per host (`dispatcher.voiceCallActive`).
    /// Cleared on disconnect, `dropDispatcher`, and host teardown so a stale lock can never stick.
    private var dispatcherVoiceCallActive: [String: Bool] = [:]
    /// Monotonic per-host sequence bumped whenever `dispatcherVoiceCallActive` is updated or cleared,
    /// so an in-flight capabilities read or initial `connectCaps` cannot clobber a newer WebSocket event.
    private var dispatcherVoiceUpdateSequence: [String: UInt64] = [:]
    /// Hosts whose snapshot says `ptyHost.platform == "win32"`, for reading Windows paths.
    private var windowsHosts: Set<String> = []
    /// Lightweight references from the last complete snapshot; REST catalog refreshes reuse these.
    private var iconCatalog: [String: CompanionIconCatalog] = [:]
    private let iconStore: CompanionIconStore
    private let appearanceCache: CompanionAppearanceCache
    private var helperLabelsCache: [String: (revision: String, labels: CompanionHelperRouting.Labels)] = [:]
    private var consumedHelperRequests = CompanionConsumedHelperRequests()
    /// Wall time for helper-request expiry checks and tombstone pruning. Tests drive it rather than wait.
    var helperRequestClock: AnnexClock = .live
    /// Grant requests this connection saw resolved or answered, by host. A snapshot read before the answer can't bring
    /// one back; only its `grant_request:opened` (a lasting Allow that couldn't be saved) does. Cleared on reconnect.
    private var resolvedGrantRequests: [String: Set<String>] = [:]
    /// Presentations dismissed, opened or closed, by host, under the control epoch they were seen in. A snapshot read
    /// before the desktop cleared one, or a replayed `presented`, can't bring it back. Kept across reconnects; a new
    /// epoch (the desktop restarted) starts empty, as ids can be reused.
    private var dismissedArtifactPresentations: [String: (epoch: String?, ids: Set<String>)] = [:]
    /// The latest Dispatcher helper read per host. An older read that lands later is dropped.
    private var helperPermissionReads: [String: UUID] = [:]

    /// How long an unreachable computer may show Connecting or Reconnecting before it settles as offline. Whichever
    /// comes first ends it: this many failed attempts, or this much time. An attempt at a computer that is switched
    /// off can wait out a whole request timeout, so the attempt count alone would leave a spinner up for minutes.
    nonisolated static let settledOfflineAttemptThreshold = 4
    var briefReconnectLimit: Duration = .seconds(20)
    /// Times the brief period and stamps last-seen. Tests drive it rather than wait.
    var reconnectClock: AnnexClock = .live
    /// One host's reconnect presentation, from losing its connection until it is `.connected` again. The transport
    /// retries with its own backoff throughout; this only decides what the person sees.
    private struct ReconnectPresentation {
        /// Failed attempts since the connection was lost or the person asked to retry. The transport's own attempt
        /// number also counts drops between short-lived connections, and restarts when a route changes.
        var failures = 0
        /// Shown as `.offline`. Background attempts stay silent until one opens a connection.
        var isSettled = false
        /// A settled host's transport has begun connecting, which `connection` doesn't show.
        var isProbing = false
        var deadline: Task<Void, Never>?
    }
    private var reconnects: [String: ReconnectPresentation] = [:]
    private let lastSeenCache: CompanionLastSeenCache

    init(iconStore: CompanionIconStore = .shared, appearanceCache: CompanionAppearanceCache = .init(),
         lastSeenCache: CompanionLastSeenCache = .init()) {
        self.iconStore = iconStore
        self.appearanceCache = appearanceCache
        self.lastSeenCache = lastSeenCache
    }
    /// A command as first sent, for its retries. Keyed by machine too: a command id names one command on one desktop,
    /// and the desktop ties its receipt to the command as sent, agent reference included.
    private var savedCommands: [CompanionCommandKey: AnnexCommand] = [:]
    private var expiredCommandIDs: Set<CompanionCommandKey> = []
    private struct PolicyRead {
        let policy: CompanionExecutionPolicy
        let sleeping: Bool
        let transportID: UUID
        let receivedAt: Date
    }
    private struct PolicyReadKey: Hashable { let target: CompanionTarget; let handle: String }
    private var policyReads: [PolicyReadKey: PolicyRead] = [:]
    private struct QuickSpawnRead {
        var options: CompanionCreateOptions
        var epoch: String
        var transportID: UUID
    }
    private var quickSpawnReads: [CompanionProjectTarget: QuickSpawnRead] = [:]
    private var quickSpawnReadGenerations: [CompanionProjectTarget: UUID] = [:]
    private var policyCommandOwners: [CompanionCommandKey: UUID] = [:]
    private struct HandoffChoicesKey: Hashable { let target: CompanionTarget; let responseID: String? }
    private enum WorkflowScope: Equatable { case groupCreate(String), handoff(CompanionTarget) }
    private struct WorkflowOperation {
        let command: AnnexCommand
        let scope: WorkflowScope
        let transportID: UUID
        var unresolved = true
    }
    private var handoffListGenerations: [CompanionTarget: UUID] = [:]
    private var handoffChoices: [HandoffChoicesKey: CompanionHandoffChoicesRead] = [:]
    private var handoffChoiceGenerations: [HandoffChoicesKey: UUID] = [:]
    private var workflowOperations: [CompanionCommandKey: WorkflowOperation] = [:]
    private struct RoleReadProof {
        let witness: CompanionRemoteReadWitness
        let holderIDs: Set<String>
    }
    private struct RoleOperation {
        let target: CompanionGroupTarget
        let change: AnnexGroupRoleChange
        let epoch: String
        let transportID: UUID
        var outcome: CompanionGroupRoleOutcome?
        var checkGeneration: UUID?
    }
    private var roleReadProofs: [CompanionGroupTarget: RoleReadProof] = [:]
    private var roleReadGenerations: [CompanionGroupTarget: UUID] = [:]
    private var roleOperations: [CompanionCommandKey: RoleOperation] = [:]
    /// Value-only v2 receipts and mutation tombstones survive reconnect; never a retry queue.
    private var providerV2CapabilityRevisions: [String: UUID] = [:]
    private var providerV2Attempted: Set<CompanionCommandKey> = []
    private var providerV2Unresolved: Set<CompanionTarget> = []
    private var providerV2Applied: [CompanionTarget: CompanionProviderV2Applied] = [:]
    private var requestedUpdateVersions: [String: String] = [:]
    private var updateEpochChanged: Set<String> = []
    private var snapshotEpochs: [String: String] = [:]
    private var appUpdateCheckRevisions: [CompanionCommandKey: UUID] = [:]
    private var pendingEvents: [String: [AnnexTransportEvent]] = [:]
    private var snapshotWork: [String: UUID] = [:]
    private var eventDrainTasks: [String: Task<Void, Never>] = [:]
    private var overflowRecoveryTasks: [String: Task<Void, Never>] = [:]
    private let streamDiagnostics = CompanionStreamDiagnostics()
    private var isSuspended = false
    private var lifecycleGeneration = UUID()
    /// How long a launch or foreground connection may go unanswered before `onConnectStalled` looks for another route.
    /// A reachable computer usually answers well within it; a dead route would otherwise wait out a 30 s request.
    var connectFailoverGrace: Duration = .milliseconds(600)
    /// Times that wait. Tests drive it rather than sleep.
    var connectFailoverClock: AnnexClock = .live
    private var connectStallTasks: [String: Task<Void, Never>] = [:]
    /// The phone's latest network path, for computers registered after it was reported.
    private var networkPath: AnnexNetworkPathSnapshot?
    /// The last path delivery to each host. Each waits for the one before it, so a host never ends on an older path.
    private var networkPathDeliveries: [String: Task<Void, Never>] = [:]
    /// The last request to each host to hold events while the app is away. A return waits for it: a desktop that heard
    /// of the return first would go on holding.
    private var leaseRequests: [String: Task<Void, Never>] = [:]
    enum GraceTransition: Sendable { case began, returned }
    /// The background grace window, with every connection still open: `began` runs before the phase change returns to
    /// the system, `returned` when the app comes back inside the window, before any connection is probed.
    var onGraceTransition: ((GraceTransition) -> Void)?
    /// Called once when a host's launch or foreground connection is still unanswered after `connectFailoverGrace`.
    /// The attempt keeps running: only another saved route that answers should replace it.
    var onConnectStalled: ((String) -> Void)?
    /// Called when a host stops answering at its saved address while the app is active.
    var onUnreachable: ((String) -> Void)?
    /// Membership arrives only over the host's authenticated transport.
    var onNetwork: ((String, AnnexNetworkSnapshot) async -> Void)?
    var onNetworkRefusal: ((String) async -> Void)?
    /// Voice call events (#1024), already decoded by the voice wire adapter. Text only, never logged.
    var onVoiceEvent: ((String, CompanionVoiceEvent) -> Void)?
    /// Group calls (#5189): a live `voice.group.snapshot` event's payload, for the group transport to decode. Never logged.
    var onVoiceGroupSnapshot: ((String, AnnexJSON) -> Void)?
    /// A registration for a host whose pairing incarnation changed (a re-pair), before its transport is
    /// installed. Voice ends that host's call here; an unrelated host or a route-only relocation never calls it.
    var onVoicePairingReplaced: ((String) -> Void)?
    /// The pairing a new voice session on this host would start on. Nil while unregistered, retired or held.
    func voiceBinding(hostID: String) -> CompanionVoicePairingBinding? {
        guard pairingHolds[hostID] == nil, let registration = voicePairings[hostID],
              registeredTransportIDs[hostID] != nil else { return nil }
        return .init(hostID: hostID, incarnation: registration.pairingIncarnation, epoch: voiceEpochs[hostID, default: Self.initialVoiceEpoch])
    }
    private static let initialVoiceEpoch = UUID()
    /// One voice broker request over that host's own authenticated transport, only while the pairing the
    /// session started on is still current. Checked at send time: a request bound to a replaced pairing
    /// is refused rather than sent with the new pairing's credential.
    func voice(binding: CompanionVoicePairingBinding, route: AnnexVoiceRoute, body: Data?) async throws -> AnnexHTTPResponse {
        guard voiceBinding(hostID: binding.hostID) == binding, let transport = transports[binding.hostID] else {
            throw AnnexTransportError.credentialMissing
        }
        return try await transport.voice(route, body: body)
    }
    /// One heartbeat for a voice session, on the event socket of the pairing the session started on, only while
    /// that pairing is still current (same check as `voice(binding:…)`).
    func voiceHeartbeat(binding: CompanionVoicePairingBinding, sessionID: String, seq: Int, playbackDrained: Bool = false) async throws {
        guard voiceBinding(hostID: binding.hostID) == binding, let transport = transports[binding.hostID] else {
            throw AnnexTransportError.credentialMissing
        }
        try await transport.sendVoiceHeartbeat(sessionID: sessionID, seq: seq, playbackDrained: playbackDrained)
    }
    /// Whether registering this would replace the installed pairing for its host. The same registration (same
    /// transport identity) or a route-only relocation of the installed pairing is not a replacement.
    func replacesVoicePairing(_ registration: AnnexTransportRegistry.Registration) -> Bool {
        guard let current = voicePairings[registration.host.hostID] else { return true }
        if current.transportID == registration.transportID { return false }
        return !registration.continuesPairing(of: current)
    }
    /// Ends voice's binding for a host: every session bound before this is refused from now on, and the host's
    /// call ends. New calls bind to whatever registration is installed next.
    func retireVoicePairing(hostID: String) {
        voiceEpochs[hostID] = UUID()
        onVoicePairingReplaced?(hostID)
    }
    /// The shared fail-closed boundary. Synchronously removes the host's installed transport and everything bound
    /// to it: its lease (so no holder can use it again), its event/refresh work, its identity and voice binding,
    /// and any in-flight registration for it. The registry may already hold a credential that this transport
    /// would read at send time for a different pairing, so no route may keep it. The host stays listed until a
    /// registration is installed.
    func retireInstalledTransport(hostID: String) {
        transportLeases.removeValue(forKey: hostID)?.retire()
        registrationIntents.removeValue(forKey: hostID)
        invalidateEvents(hostID: hostID)
        // A new pairing may reach the same run and session, but must establish its own chat validators.
        chatBases = chatBases.filter { $0.key.hostID != hostID }
        stopWatchingForStall(hostID: hostID)
        transports.removeValue(forKey: hostID)
        registeredTransportIDs.removeValue(forKey: hostID)
        voicePairings.removeValue(forKey: hostID)
        retireVoicePairing(hostID: hostID)
        // A different pairing starts over, even for a computer that had settled as offline.
        endReconnectPresentation(hostID: hostID)
        if hosts[hostID] != nil {
            beginReconnectPresentation(hostID: hostID)
            if hosts[hostID]?.connection != .connecting {
                setUnavailable(.connecting, hostID: hostID)
                emitHosts()
            }
        }
    }
    /// A pairing for this host is starting. The registry may store a new credential at any point before the new
    /// registration reaches this service, so the installed transport is retired now and nothing is installed for
    /// the host (other than by the pairing itself) until `finishPairing`.
    func beginPairing(hostID: String) {
        pairingHolds[hostID, default: 0] += 1
        pairingGenerations[hostID, default: 0] += 1
        retireInstalledTransport(hostID: hostID)
    }
    func isPairing(hostID: String) -> Bool { pairingHolds[hostID] != nil }
    /// Ends a pairing attempt on every exit path (success, failure, cancellation). Returns true when the committed
    /// registration is not the one installed: the host is left with no transport and must be re-synchronised from
    /// the registry, the owner of the committed credential. The caller does that outside the cancelled task.
    @discardableResult
    func finishPairing(hostID: String, committed: AnnexTransportRegistry.Registration?) -> Bool {
        if let count = pairingHolds[hostID] { pairingHolds[hostID] = count > 1 ? count - 1 : nil }
        pairingGenerations[hostID, default: 0] += 1
        if let committed, registeredTransportIDs[hostID] == committed.transportID,
           voicePairings[hostID]?.pairingIncarnation == committed.pairingIncarnation { return false }
        retireInstalledTransport(hostID: hostID)
        return true
    }
    /// What callers that register registrations read from the registry capture BEFORE that read: a pairing of a
    /// host that starts or ends after it makes such a registration stale, however long the caller suspends.
    struct PairingSnapshot: Sendable, Equatable { fileprivate let generations: [String: Int] }
    func pairingSnapshot() -> PairingSnapshot { .init(generations: pairingGenerations) }
    /// True when a registration read after `snapshot` may still be installed: no pairing of its host started or
    /// ended since, and none is in progress.
    func isCurrent(_ snapshot: PairingSnapshot, hostID: String) -> Bool {
        pairingHolds[hostID] == nil && snapshot.generations[hostID, default: 0] == pairingGenerations[hostID, default: 0]
    }
    var registeredHostIDs: Set<String> { Set(transports.keys) }
    func hasRegistration(_ registration: AnnexTransportRegistry.Registration) -> Bool {
        registeredTransportIDs[registration.host.hostID] == registration.transportID &&
            hosts[registration.host.hostID]?.contentPermissionScope == registration.contentPermissionScope
    }
    func installedLease(for registration: AnnexTransportRegistry.Registration) -> CompanionLeasedTransport? {
        guard hasRegistration(registration), let lease = transportLeases[registration.host.hostID], lease.isLive else { return nil }
        return lease
    }
    /// Addresses a connected desktop reports for itself (home Wi-Fi, Tailscale).
    var onRoutes: ((String, AnnexCapabilities.Routes) -> Void)?
    /// Runs on resume before any host reconnects, so it must not wait on a computer. Returns the hosts it is already
    /// connecting itself.
    var prepareResume: (() async -> Set<String>)?

    func events() -> AsyncStream<CompanionEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            subscribers[id] = continuation
            continuation.yield(.hosts(sortedHosts))
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor [weak self] in self?.subscribers.removeValue(forKey: id) }
            }
        }
    }

    /// The optional barrier is scoped to this call (never retained) so tests can hold initial
    /// registration before icon work without blocking an actor thread or changing platform coverage.
    /// `watchesForStall` reports this first connection through `onConnectStalled` if its route doesn't answer soon.
    func register(_ registration: AnnexTransportRegistry.Registration, observedBefore snapshot: PairingSnapshot? = nil,
                  duringPairing: Bool = false, watchesForStall: Bool = false, beforeIconWork: (@Sendable () async -> Void)? = nil) async {
        let id = registration.host.hostID
        // A registration read from the registry before a pairing of its host started or ended may be the one that
        // pairing replaced: refuse it, touching nothing, so it can never displace the pairing's registration.
        if let snapshot, !isCurrent(snapshot, hostID: id) { return }
        // Synchronously, before any suspension and even for cancelled work: a new pairing incarnation retires
        // voice's binding to the old one and ends that host's call, so nothing for the old session can go out
        // over the new pairing. The registry has already committed it; only installing it may be abandoned.
        if replacesVoicePairing(registration) {
            if !Task.isCancelled || duringPairing || pairingHolds[id] != nil {
                retireInstalledTransport(hostID: id)
            } else {
                // A cancelled late registration outside any pairing never installs, so it must not tear down a
                // newer installed transport. It still ends a voice binding it would replace (fail closed).
                voicePairings.removeValue(forKey: id)
                retireVoicePairing(hostID: id)
            }
        }
        guard !Task.isCancelled else { return }
        // While a pairing for this host is in progress only that pairing installs a registration.
        guard duringPairing || pairingHolds[id] == nil else { return }
        // Pairing/restore registration remains authoritative across phase changes. Only cancelled
        // work is abandoned; current suspension decides whether the retained host may connect.
        let intent = UUID()
        registrationIntents[id] = intent
        await beforeIconWork?()
        await iconStore.activate(host: id)
        guard !Task.isCancelled, registrationIntents[id] == intent else { return }
        let transport = CompanionLeasedTransport(registration.transport)
        // Never conditional: the store fetches only after finding no usable bytes for this version, and a 304 has none.
        await iconStore.setFetcher(for: id) { key, _ in
            let response = try await transport.icon(kind: key.kind.rawValue, id: key.id, version: key.version, ifNoneMatch: nil)
            return .init(status: response.status, contentType: response.contentType ?? "", data: response.data,
                         version: CompanionIconMetadata.version(etag: response.etag))
        }
        guard !Task.isCancelled, registrationIntents[id] == intent else { transport.retire(); return }
        let appearance = appearanceCache.read()[id]
        if hosts[id] == nil, let appearance {
            iconCatalog[id] = appearance.icons
        }
        await iconStore.setReferences(iconCatalog[id]?.references ?? [], for: id)
        guard !Task.isCancelled, registrationIntents[id] == intent else { transport.retire(); return }
        invalidateEvents(hostID: id)
        forgetResumption(hostID: id)
        stopWatchingForStall(hostID: id)
        policyReads = policyReads.filter { $0.key.target.hostID != id }
        quickSpawnReads = quickSpawnReads.filter { $0.key.hostID != id }
        quickSpawnReadGenerations = quickSpawnReadGenerations.filter { $0.key.hostID != id }
        transportLeases.removeValue(forKey: id)?.retire()
        transportLeases[id] = transport
        transports[id] = transport
        registeredTransportIDs[id] = registration.transportID
        voicePairings[id] = registration
        if let networkPath { deliver(networkPath, to: transport, hostID: id) }
        let endpoint = registration.host.endpoint
        var host = hosts[id] ?? .init(id: id, name: "", endpoint: "", connection: .connecting, projects: [])
        if hosts[id] == nil, let appearance { host.theme = appearance.theme }
        host.contentPermissionScope = registration.contentPermissionScope
        host.name = registration.alias.isEmpty ? endpoint.host : registration.alias
        host.endpoint = "\(endpoint.host):\(endpoint.port)"
        // A new route for a settled computer is another silent attempt; anything else shows a brief Connecting.
        let staysSettled = reconnects[id]?.isSettled == true && host.connection == .offline
        if hosts[id] == nil { host.lastSeen = lastSeenCache.read()[id] }
        hosts[id] = host
        if !staysSettled {
            beginReconnectPresentation(hostID: id)
            setUnavailable(.connecting, hostID: id)
        }
        emitHosts()
        guard let generation = await subscribe(to: transport, hostID: id), eventGenerations[id] == generation else { return }
        guard !Task.isCancelled, registrationIntents[id] == intent, !isSuspended else {
            if isSuspended { pauseReconnectPresentation(hostID: id); setUnavailable(.offline, hostID: id); emitHosts() }
            return
        }
        if watchesForStall { watchForStall(hostID: id) }
        do { try await transport.connect() }
        catch {
            guard !isSuspended, eventGenerations[id] == generation else { return }
            endReconnectPresentation(hostID: id)
            setUnavailable(.failed(Self.readableError(error)), hostID: id); emitHosts()
        }
    }

    func history(for target: CompanionTarget) async throws -> CompanionHistory {
        let detailedStart = CompanionDetailedPerformance.begin(); CompanionDetailedPerformance.refresh(.history, .started)
        defer { CompanionDetailedPerformance.refresh(.history, .completed, since: detailedStart) }
        return try await AnnexTelemetry.shared.measure(.history) {
            let transport = try transport(for: target.hostID)
            let generation = UUID()
            let previousSessionID = projections[target]?.sessionID
            let previousSequence = projections[target]?.lastSequence ?? 0
            let hostToken = projectionOrder[target.hostID, default: .init()].token
            let chatRevision = projectionOrder[target.hostID]?.chatRevision(target)
            let observedBeforeRead = projectionOrder[target.hostID]?.observedSequence
            historyGenerations[target] = generation
            if buffers[target] == nil {
                buffers[target] = []
                bufferHostSequences[target] = []
            }
            // Set when the desktop can send only what a chat missed. Without it every read is the whole history, as before.
            let deltaEpoch = capabilities[target.hostID].flatMap { $0.supportsChatDelta ? $0.epoch : nil }
            let start = deltaEpoch.flatMap { chatStart(for: target, epoch: $0) }
            let chatBreak = chatBreaks[target.hostID]
            do {
                let read: CompanionChatBase.Read = if deltaEpoch == nil {
                    .page(try await transport.read(.chat(agentID: target.agentID)), etag: nil)
                } else {
                    try await CompanionChatBase.read(agentID: target.agentID, from: start, transport: transport)
                }
                guard historyGenerations[target] == generation, projectionOrder[target.hostID]?.token == hostToken else { throw CancellationError() }
                // What the desktop says of the chat now; nil when it says nothing changed.
                let snapshot: AnnexJSON?
                var etag = start?.base.etag
                var projection: CompanionChatProjector
                switch (read, start) {
                case (.page(let page, let tag), _):
                    snapshot = page; etag = tag
                    projection = await CompanionChatProjector.replaying(page)
                case (.tail(let pages, let tag), let start?):
                    snapshot = pages.last; etag = tag
                    projection = await start.transcript.appending(pages)
                case (.unchanged, let start?):
                    snapshot = nil
                    projection = start.transcript
                case (.tail, nil), (.unchanged, nil): throw AnnexTransportError.malformedResponse
                }
                // The replay is a second wait. A newer load, a reconnect or a cancellation during it wins, as during the read;
                // live events kept going to the buffer.
                guard historyGenerations[target] == generation, projectionOrder[target.hostID]?.token == hostToken else { throw CancellationError() }
                try Task.checkCancellation()
                if projection.sessionID == projections[target]?.sessionID {
                    projection.restoreCommandIDs(projections[target]?.commandIDsByMessage ?? [:])
                }
                if case .object? = snapshot?["chatControls"], let previous = projections[target], previous.sessionID == projection.sessionID {
                    projection.controls.awaitingEfforts = previous.controls.awaitingEfforts && projection.effortsSequence <= previous.effortsSequence
                }
                let isReadOnly = snapshot.map { $0["readOnly"].boolValue || $0["sessionId"] == .null } ?? start?.base.isReadOnly ?? false
                if isReadOnly, let snapshot {
                    projection.capabilities = snapshot["canStart"].boolValue && capabilities[target.hostID]?.commands.contains("agent.start") == true ? [.chat, .wake] : []
                }
                guard projectionOrder[target.hostID]?.canInstallHistory(projection.sessionID, target: target, since: chatRevision) != false else {
                    throw CompanionHistoryReadChanged(message: "The conversation changed while loading. Refresh to synchronize its current session.")
                }
                var hasEarlierMessages = start?.base.hasEarlierMessages ?? false, nextBeforeSequence = start?.base.nextBeforeSequence
                let fileLinkRules: CompanionFileLinkRules
                if case .page(let page, _) = read {
                    hasEarlierMessages = page["truncated"].boolValue
                    nextBeforeSequence = CompanionChatBase.cursor(in: page)
                }
                if let snapshot { fileLinkRules = CompanionFileLinkRules.from(snapshot: snapshot, windows: windowsHosts.contains(target.hostID)) }
                else { fileLinkRules = start?.base.fileLinkRules ?? .init() }
                var base: CompanionChatBase?
                if let deltaEpoch, let session = projection.sessionID, snapshot == nil || snapshot?["epoch"]?.string == deltaEpoch {
                    base = .init(epoch: deltaEpoch, sessionID: session,
                                 sequence: max(projection.lastSequence, snapshot?["lastSeq"]?.integer.flatMap(Int.init(exactly:)) ?? start?.base.sequence ?? 0),
                                 hasEarlierMessages: hasEarlierMessages, nextBeforeSequence: nextBeforeSequence,
                                 fileLinkRules: fileLinkRules, isReadOnly: isReadOnly, etag: etag, mark: .init(projection),
                                 // Events between this answer and the connection's new baseline reached neither.
                                 beforeBreak: chatBreaks[target.hostID] == chatBreak ? nil : projection)
                }
                // A REST page must cover the state already observed when it began;
                // later buffered deltas cannot repair a missing earlier prefix.
                if projection.sessionID == previousSessionID, projection.lastSequence < previousSequence,
                   var current = projections[target] {
                    if isReadOnly {
                        current.endSession(projection.status)
                        current.capabilities = projection.capabilities
                    } else if current.sessionStartSequence == nil, let caps = snapshot?["capabilities"], caps != .null {
                        // If we missed this session's start before it entered the catalog,
                        // the read still supplies its capabilities, not older timeline data.
                        current.updateCapabilities(caps)
                    }
                    projection = current
                    base = chatBases[target]
                    // The kept transcript may reach further back than this page, and without a base nothing says how far.
                    hasEarlierMessages = base?.hasEarlierMessages ?? hasEarlierMessages
                    nextBeforeSequence = base?.nextBeforeSequence
                }
                if chatBreaks[target.hostID] != chatBreak { projection.controls.awaitingStartModel = false }
                // Live events received while HTTP was in flight are applied after its snapshot.
                let buffered = takeBufferedChat(for: target)
                var needsRefresh = false
                var installedOrder = projectionOrder[target.hostID, default: .init()]
                var appliedHostSequence = observedBeforeRead
                installedOrder.installHistory(projection.sessionID, target: target, observedBeforeRead: observedBeforeRead)
                for (event, hostSequence) in buffered {
                    if event["sessionId"]?.string == projection.sessionID {
                        projection.allowsHistoricalQueueInference = false
                        projection.apply(event)
                        // A start in the buffer waits for its model again, but the missed event may have named it.
                        if chatBreaks[target.hostID] != chatBreak { projection.controls.awaitingStartModel = false }
                        if let hostSequence {
                            appliedHostSequence = appliedHostSequence.map { max($0, hostSequence) } ?? hostSequence
                        }
                    } else if installedOrder.admitChat(event, target: target, projectedSession: projection.sessionID, hostSequence: hostSequence) {
                        // Cross-session sequence numbers cannot establish whether a
                        // different session began before or after the HTTP snapshot.
                        needsRefresh = true
                    }
                    // A foreign or retired old-session non-start event cannot
                    // roll a newer authoritative snapshot back or fail its load.
                }
                if needsRefresh {
                    breakChat(target)
                    emit(.resyncRequired(hostID: target.hostID))
                    throw CompanionServiceError.unavailable("The conversation changed while loading. Refresh to synchronize its current session.")
                }
                if isReadOnly { readOnly.insert(target) } else { readOnly.remove(target) }
                projectionOrder[target.hostID, default: .init()].installHistory(projection.sessionID, target: target, observedBeforeRead: appliedHostSequence)
                projections[target] = projection
                chatBases[target] = base
                updateAgent(target, projection: projection)
                emitHosts()
                // Whether it can be woken isn't part of what the desktop compares.
                if isReadOnly, snapshot == nil { Task { [weak self] in await self?.refreshWakePermission(for: target) } }
                return .init(items: projection.items, hasEarlierMessages: hasEarlierMessages, nextBeforeSequence: nextBeforeSequence, lastSequence: projection.lastSequence, sessionID: projection.sessionID,
                             fileLinkRules: fileLinkRules,
                             capabilities: availableCapabilities(projection.capabilities, target: target))
            } catch {
                guard historyGenerations[target] == generation, projectionOrder[target.hostID]?.token == hostToken else { throw CancellationError() }
                let pending = takeBufferedChat(for: target)
                for (event, hostSequence) in pending {
                    project(event, target: target, hostSequence: hostSequence)
                    if chatBreaks[target.hostID] != chatBreak { projections[target]?.controls.awaitingStartModel = false }
                }
                if error is CompanionHistoryReadChanged { throw error }
                // Kept apart so the store can read once more; its text is the generic one shown today.
                if case .rejected(409, "chat_read_changed", _)? = error as? AnnexTransportError {
                    throw CompanionHistoryReadChanged(message: Self.readableError(error))
                }
                throw CompanionServiceError.unavailable(Self.readableError(error))
            }

        }
    }

    func earlierHistory(for target: CompanionTarget, sessionID: String, before: Int64,
                        whenReady: @MainActor () async throws -> Void) async throws -> CompanionEarlierHistory {
        let transport = try transport(for: target.hostID)
        let generation = historyGenerations[target], hostToken = projectionOrder[target.hostID, default: .init()].token
        // A read of the chat replaces the transcript this page would join, whether it began before this one or during it.
        func stillJoins() -> Bool {
            buffers[target] == nil && historyGenerations[target] == generation
                && projectionOrder[target.hostID]?.token == hostToken && projections[target]?.sessionID == sessionID
        }
        guard stillJoins() else { throw CancellationError() }
        let page: AnnexJSON
        do {
            page = try await AnnexTelemetry.shared.measure(.history) {
                try await transport.read(.chatHistory(agentID: target.agentID, sessionID: sessionID, beforeSeq: before,
                                                      limit: CompanionChatBase.earlierLimit))
            }
        } catch {
            guard stillJoins(), !Task.isCancelled, !(error is CancellationError) else { throw CancellationError() }
            throw CompanionServiceError.unavailable(Self.readableError(error))
        }
        // The chat can have moved on during the read. Its answer is then neither an error to show nor worth replaying.
        guard stillJoins() else { throw CancellationError() }
        guard page["sessionId"]?.string == sessionID else {
            throw CompanionServiceError.unavailable("Earlier messages are no longer available.")
        }
        let older = await CompanionChatProjector.replayingEarlier(page, sessionID: sessionID, before: before)
        try await whenReady()
        try Task.checkCancellation()
        // From here to the return nothing waits, so no live event falls between the two transcripts.
        guard stillJoins(), var projection = projections[target] else { throw CancellationError() }
        let joined = projection.prepend(older)
        projections[target] = projection
        let hasEarlierMessages = page["truncated"].boolValue, next = CompanionChatBase.cursor(in: page, before: before)
        // Catching up continues from the base, so it has to reach as far back as what's shown.
        if chatBases[target]?.sessionID == sessionID {
            _ = chatBases[target]?.beforeBreak?.prepend(older)
            chatBases[target]?.hasEarlierMessages = hasEarlierMessages
            chatBases[target]?.nextBeforeSequence = next
        }
        return .init(items: joined.added, completed: joined.completed, hasEarlierMessages: hasEarlierMessages,
                     nextBeforeSequence: next, lastSequence: projection.lastSequence)
    }

    func agentBuffer(for target: CompanionTarget) async throws -> AnnexAgentBuffer {
        guard hosts[target.hostID]?.connection.canOperate == true,
              hosts[target.hostID]?.agent(for: target)?.executionMode == "pty" else {
            throw CompanionServiceError.unavailable("Reconnect to the agent's terminal on your computer.")
        }
        let identity = registeredTransportIDs[target.hostID]
        let epoch = hosts[target.hostID]?.controlEpoch
        let buffer: AnnexAgentBuffer
        do { buffer = try await transport(for: target.hostID).agentBuffer(agentID: target.agentID) }
        catch is CancellationError { throw CancellationError() }
        catch let error as CompanionServiceError { throw error }
        catch { throw CompanionServiceError.unavailable(Self.readableError(error)) }
        guard registeredTransportIDs[target.hostID] == identity, hosts[target.hostID]?.controlEpoch == epoch,
              hosts[target.hostID]?.connection.canOperate == true,
              hosts[target.hostID]?.agent(for: target)?.executionMode == "pty" else { throw CancellationError() }
        return buffer
    }

    func sessions(for target: CompanionTarget) async throws -> [CompanionSessionSummary] {
        return try await AnnexTelemetry.shared.measure(.archive) {
            let value: AnnexJSON
            do { value = try await transport(for: target.hostID).read(.chatSessions(agentID: target.agentID)) }
            catch let error as CompanionServiceError { throw error }
            catch { throw CompanionServiceError.unavailable(Self.sessionsReadError(error)) }
            return value["sessions"].arrayValue.compactMap { session in
                guard let id = session["sessionId"]?.string else { return nil }
                return CompanionSessionSummary(id: id, title: session["title"]?.string ?? "Conversation",
                    lastActiveAt: session["lastActiveAt"]?.integer.map { Date(timeIntervalSince1970: Double($0) / 1000) },
                    provider: session["provider"]?.string)
            }.sorted { ($0.lastActiveAt ?? .distantPast) > ($1.lastActiveAt ?? .distantPast) }

        }
    }

    /// The desktop answers 404 agent_not_found for a removed agent and 500 chat_sessions_failed when it can't read its store.
    static func sessionsReadError(_ error: Error) -> String {
        switch error as? AnnexTransportError {
        case .rejected(_, _, let message?): message
        case .rejected(404, let code?, _): CompanionAgentCommandError.message(code: code, message: nil) ?? readableError(error)
        case .rejected(500, _, _): "The computer couldn't read this agent's past conversations. Try again later."
        default: readableError(error)
        }
    }

    func archive(for target: CompanionTarget, sessionID: String) throws -> any CompanionArchiveReading {
        CompanionArchiveReader(transport: try transport(for: target.hostID), target: target, sessionID: sessionID,
                               windows: windowsHosts.contains(target.hostID))
    }

    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt {
        let kind: AnnexCommand.Kind
        if readOnly.contains(request.target) || projections[request.target]?.sessionID == nil {
            // `agent.start` carries text only; the desktop answers an image upload for a stopped agent with `not_chat`.
            guard request.attachmentIDs.isEmpty else { throw CompanionServiceError.rejected(Self.notChatMessage) }
            // Resume the last session when there is one; the desktop starts fresh when asked to resume none.
            let hasSession = hosts[request.target.hostID]?.agent(for: request.target)?.hasSession
            kind = .start(agentID: request.target.agentID, message: request.text, resume: request.wakeChoice?.resume ?? hasSession ?? true)
        } else {
            guard request.wakeChoice == nil else {
                throw CompanionServiceError.rejected("This agent is already awake. Review its current chat before sending the first message.")
            }
            kind = .send(agentID: request.target.agentID, sessionID: try session(for: request.target), text: request.text,
                         delivery: request.isSteering ? .steer : request.queueIfBusy ? .queued : .auto, attachmentIDs: request.attachmentIDs)
        }
        let receipt = try await execute(kind, id: request.clientCommandID, hostID: request.target.hostID)
        if case .start = kind {
            // A message can wake a sleeping durable too. Reconcile the newly
            // running session before another send, rather than starting it twice.
            do { _ = try await history(for: request.target) }
            catch { emit(.resyncRequired(hostID: request.target.hostID)) }
        }
        if let messageID = receipt.result?["messageId"]?.string {
            if let item = projections[request.target]?.reconcile(messageID: messageID, commandID: request.clientCommandID) {
                emit(.upsert(request.target, item, sequence: nil))
            }
        }
        return .init(clientCommandID: request.clientCommandID)
    }

    func upload(_ image: CompanionImageAttachment, target: CompanionTarget) async throws -> String {
        return try await AnnexTelemetry.shared.measure(.upload) {
            guard capabilities[target.hostID]?.attachments?.isUsable == true else {
                throw CompanionServiceError.unavailable("This computer can't take images.")
            }
            do {
                return try await transport(for: target.hostID).upload(agentID: target.agentID, data: image.bytes.data, mimeType: image.mimeType).attachmentId
            } catch { throw Self.uploadError(error) }
        }
    }

    nonisolated static let notChatMessage = "Start this agent before sending images."

    /// An upload whose reply was lost is harmless (the next try gets a new id), so every failure here can be retried.
    static func uploadError(_ error: Error) -> Error {
        switch error as? AnnexTransportError {
        case .rejected(409, "not_chat", _): return CompanionServiceError.rejected(notChatMessage)
        case .rejected(409, "images_not_supported", _): return CompanionAttachmentError.imagesNotSupported
        case .rejected(409, "voice_call_active", let message):
            return CompanionServiceError.voiceCallActive(voiceCallActiveMessage(message))
        case .rejected(413, _, _): return CompanionServiceError.rejected("This image is too large for the computer.")
        case .rejected(415, _, _): return CompanionServiceError.rejected("The computer can't read this image.")
        case .rejected(404, "agent_not_found", _): return CompanionServiceError.rejected("This agent is no longer on your computer.")
        // `empty_body` / `upload_failed`: the request didn't arrive whole.
        case .rejected(400, _, _): return CompanionServiceError.rejected("The image couldn't be uploaded. Check the connection and try again.")
        case .rateLimited(_, let seconds): return CompanionAttachmentError.rateLimited(retryAfter: seconds)
        case .some(let error): return CompanionServiceError.rejected(readableError(error))
        case nil:
            if error is CancellationError { return error }
            return CompanionServiceError.rejected("The image couldn't be uploaded. Check the connection and try again.")
        }
    }

    func wake(_ target: CompanionTarget, resume: Bool, clientCommandID: String) async throws {
        return try await AnnexTelemetry.shared.measure(.wake) {
            guard readOnly.contains(target), projections[target]?.capabilities.contains(.wake) == true else {
                throw CompanionServiceError.rejected("Refresh the conversation before waking this agent.")
            }
            _ = try await execute(.start(agentID: target.agentID, resume: resume), id: clientCommandID, hostID: target.hostID)
            await refresh(hostID: target.hostID, forceCatalogRead: true)

        }
    }

    func statFiles(_ paths: [String], target: CompanionTarget) async throws -> Set<String> {
        guard capabilities[target.hostID] != nil, hosts[target.hostID]?.richContentAvailable == true else { return [] }
        let value = try await transport(for: target.hostID).read(.chatStat(agentID: target.agentID, paths: paths))
        return try CompanionFileStatResponse.confirmed(value, requested: paths)
    }

    func content(_ reference: CompanionContentReference, target: CompanionTarget) async throws -> CompanionContent {
        try await contentRead(reference, target: target, maximumBytes: nil)
    }
    func content(_ reference: CompanionContentReference, target: CompanionTarget, maximumBytes: Int) async throws -> CompanionContent {
        try await contentRead(reference, target: target, maximumBytes: maximumBytes)
    }
    func htmlSiblingContent(_ reference: CompanionContentReference, target: CompanionTarget) async throws -> CompanionContent {
        try await contentRead(reference, target: target, maximumBytes: nil, htmlSibling: true)
    }
    private func contentRead(_ reference: CompanionContentReference, target: CompanionTarget, maximumBytes: Int?, htmlSibling: Bool = false) async throws -> CompanionContent {
        return try await AnnexTelemetry.shared.measure(.media) {
            let hostName = hosts[target.hostID]?.name ?? "your computer"
            guard hosts[target.hostID]?.richContentAvailable == true else {
                throw CompanionServiceError.unavailable(CompanionContentReference.richContentUnavailableMessage(
                    hostName: hostName, enabled: hosts[target.hostID]?.richContentAvailable))
            }
            do { return try await fetchContent(reference, target: target, maximumBytes: maximumBytes, htmlSibling: htmlSibling) }
            catch let error as CompanionContentError { throw error }
            // A link's own answers (missing, not shared, or a route refusal) are already worded.
            catch let error as CompanionLinkError { throw error }
            catch let error as CompanionServiceError { throw error }
            catch let error as AnnexTransportError {
                if maximumBytes != nil, case .responseTooLarge = error {
                    return .init(kind: "text", name: reference.label, tooLarge: true)
                }
                if case .rejected(404, "not_found", _) = error, case .file = reference { throw CompanionLinkError.missing(hostName: hostName) }
                let message = Self.contentErrorMessage(error, reference: reference, hostName: hostName)
                if case .rejected(404, "content_unavailable", _) = error { throw CompanionContentError.unavailable(message) }
                throw CompanionServiceError.unavailable(message)
            }
            catch { throw CompanionServiceError.unavailable(Self.contentErrorMessage(error, reference: reference, hostName: hostName)) }
        }
    }

    func resolveLink(_ href: String, target: CompanionTarget) async throws -> CompanionLinkTarget {
        return try await AnnexTelemetry.shared.measure(.media) {
            let hostName = hosts[target.hostID]?.name ?? "your computer"
            guard hosts[target.hostID]?.richContentAvailable == true else {
                throw CompanionServiceError.unavailable(CompanionContentReference.richContentUnavailableMessage(
                    hostName: hostName, enabled: hosts[target.hostID]?.richContentAvailable))
            }
            _ = try requireControl(target.hostID)
            do {
                let value = try await transport(for: target.hostID).read(.chatLink(agentID: target.agentID, href: href))
                return try CompanionLinkTarget(json: value, windows: windowsHosts.contains(target.hostID))
            } catch AnnexTransportError.rejected(404, "not_found", _) {
                throw CompanionLinkError.missing(hostName: hostName)
            } catch {
                throw CompanionServiceError.unavailable(Self.linkErrorMessage(error, hostName: hostName))
            }
        }
    }

    /// The chat-link route answers a missing or refused target in its body; these are the requests it couldn't take.
    static func linkErrorMessage(_ error: Error, hostName: String) -> String {
        switch error as? AnnexTransportError {
        case .forbidden, .rejected(403, _, _): return previewAuthorizationMessage(hostName: hostName)
        case .rejected(404, "agent_not_found", _): return "This agent is no longer on \(hostName)."
        case .rejected(404, "content_unavailable", _):
            return CompanionContentReference.unavailableLinkMessage(hostName: hostName)
        case .rejected(404, "not_found", _): return CompanionLinkError.missing(hostName: hostName).localizedDescription
        case .rejected(400, _, _), .invalidEndpoint: return "This link can't be opened from the device. Open it on \(hostName)."
        case .malformedResponse: return "\(hostName) sent an answer this device can't read. Updating the computer may help."
        default: return readableError(error)
        }
    }

    private func fetchContent(_ reference: CompanionContentReference, target: CompanionTarget, maximumBytes: Int?, htmlSibling: Bool) async throws -> CompanionContent {
        let route: AnnexReadRoute
        switch reference {
        case .image(let ref):
            guard CompanionContentReference.validMediaReference(ref) else { throw AnnexTransportError.invalidEndpoint }
            route = .chatContent(agentID: target.agentID, mediaRef: ref, filePath: nil)
        case .file(let path):
            guard CompanionContentReference.isValidFilePath(path, windows: windowsHosts.contains(target.hostID)) else { throw AnnexTransportError.invalidEndpoint }
            route = .chatContent(agentID: target.agentID, mediaRef: nil, filePath: path)
        case .link(let href):
            return try await CompanionContentReference.open(link: href, hostName: hosts[target.hostID]?.name ?? "your computer", maximumFileBytes: maximumBytes,
                                                            resolve: { try await self.resolveLink($0, target: target) },
                                                            load: { try await self.contentRead($0, target: target, maximumBytes: maximumBytes) })
        case .localImage: throw AnnexTransportError.invalidEndpoint
            }
            let value: AnnexJSON
            if let maximumBytes { value = try await transport(for: target.hostID).read(route, maximumBytes: maximumBytes) }
            else { value = try await transport(for: target.hostID).read(route) }
            guard let kind = value["kind"]?.string,
                  let name = value["name"]?.string else { throw AnnexTransportError.malformedResponse }
            let fileType = CompanionHTMLSiblingAsset.FileType(name)
            let textLimit = htmlSibling && fileType == .script && (kind == "text" || kind == "script")
                ? CompanionContent.maximumPreviewBytes : CompanionContent.maximumTextPreviewBytes
            guard (value["text"]?.string?.utf8.count ?? 0) <= textLimit else { throw AnnexTransportError.responseTooLarge }
            let encoded = value["base64"]?.string
            guard (encoded?.utf8.count ?? 0) <= 12 * 1024 * 1024 else { throw AnnexTransportError.responseTooLarge }
            let bytes = encoded.flatMap { Data(base64Encoded: $0) }
            guard encoded == nil || bytes != nil, (bytes?.count ?? 0) <= CompanionContent.maximumPreviewBytes else { throw AnnexTransportError.malformedResponse }
            if kind == "zip" {
                guard capabilities[target.hostID]?.supportsZIPListing == true else {
                    return .init(kind: "other", name: name, size: value["size"]?.integer.flatMap { Int(exactly: $0) })
                }
                let listing = try CompanionZIPListing(json: value, capabilityAvailable: true, advertisedCaps: capabilities[target.hostID]?.richContent?.zipListing?.caps)
                return .init(kind: "zip", name: name, mimeType: "application/zip", size: value["size"]?.integer.flatMap { $0 >= 0 ? Int(exactly: $0) : nil },
                             truncated: listing.truncated, zipListing: listing)
            }
            let declaredMIME = value["mimeType"]?.string
            let size = value["size"]?.integer.flatMap { $0 >= 0 ? Int(exactly: $0) : nil }
            let tooLarge = value["tooLarge"].boolValue
            let truncated = value["truncated"].boolValue
            let mimeType: String?
            switch kind {
            case "image", "text", "video", "audio", "pdf":
                mimeType = declaredMIME
            case "script" where fileType == .script:
                mimeType = CompanionHTMLSiblingAsset.scriptMIMEType
            case "font", "other":
                // Desktop reports signature-verified fonts under its existing "other" kind.
                let expectedMIME = CompanionHTMLSiblingAsset.fontMIMEType(for: name)
                let fontTooLarge = expectedMIME != nil && max(size ?? 0, bytes?.count ?? 0) > CompanionHTMLSiblingLimits.fontBytes
                guard let declaredMIME, declaredMIME == expectedMIME, let bytes, !bytes.isEmpty, !fontTooLarge else {
                    return .init(kind: kind, name: name, size: size, truncated: truncated, tooLarge: tooLarge || fontTooLarge)
                }
                return .init(kind: kind, name: name, mimeType: declaredMIME, size: size, bytes: bytes,
                             truncated: truncated, tooLarge: tooLarge)
            default:
                // Unknown kinds carry metadata only.
                return .init(kind: "other", name: name, size: size, tooLarge: tooLarge)
            }
            return .init(kind: kind, name: name, mimeType: mimeType, size: size, bytes: bytes,
                         text: value["text"]?.string, truncated: truncated, tooLarge: tooLarge)
    }

    /// A preview refusal does not establish that mobile control or pairing is missing.
    private static func previewAuthorizationMessage(hostName: String) -> String {
        "\(hostName) didn't authorize this preview. Check this device's access and the computer's sharing settings."
    }

    /// Several refusals share a status code; don't present a possible cause as a known diagnosis.
    static func contentErrorMessage(_ error: Error, reference: CompanionContentReference, hostName: String) -> String {
        switch error as? AnnexTransportError {
        case .forbidden, .rejected(403, _, _): return previewAuthorizationMessage(hostName: hostName)
        case .rejected(404, "not_found", _):
            switch reference {
            case .file, .link: return CompanionLinkError.missing(hostName: hostName).localizedDescription
            case .image, .localImage: return "This image can't be previewed from \(hostName). Open it on your computer to check."
            }
        case .rejected(_, _, let message?): return message
        case .rejected(404, "agent_not_found", _): return "This agent is no longer on \(hostName)."
        // The desktop answers an invalid reference like a missing one (404 content_unavailable), so the phone does too.
        case .rejected(404, _, _), .invalidEndpoint:
            switch reference {
            case .file, .link: return CompanionContentReference.unavailableLinkMessage(hostName: hostName)
            case .image, .localImage: return "This image can't be previewed from \(hostName). Open it on your computer to check."
            }
        case .responseTooLarge: return "This file is too large to preview on your device. Open it on \(hostName)."
        case .malformedResponse: return "\(hostName) sent a preview this device can't read. Updating the computer may help."
        default: return readableError(error)
        }
    }

    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {
        _ = try await execute(.interrupt(agentID: target.agentID, sessionID: try session(for: target)), id: clientCommandID, hostID: target.hostID)
    }
    func removeQueued(_ messageID: String, target: CompanionTarget, clientCommandID: String) async throws -> Bool {
        let receipt = try await execute(.removeQueued(agentID: target.agentID, sessionID: try session(for: target), messageIDs: [messageID]),
                                        id: clientCommandID, hostID: target.hostID)
        return receipt.result?["removed"].arrayValue.contains(.string(messageID)) == true
    }
    func setModel(_ model: String, effort: CompanionEffortChoice?, target: CompanionTarget, clientCommandID: String) async throws {
        let session = try session(for: target)
        let before = projections[target]?.effortsSequence ?? 0
        let switching = projections[target]?.controls.model != model
        let receipt = try await execute(.setModel(agentID: target.agentID, sessionID: session, model: model, effort: effort), id: clientCommandID, hostID: target.hostID)
        // The new model's efforts come with its `session_info`; until then the old list doesn't apply.
        guard switching, receipt.result?["changed"] != .bool(false), projections[target]?.sessionID == session,
              (projections[target]?.effortsSequence ?? 0) <= before else { return }
        projections[target]?.controls.awaitingEfforts = true
        if let projection = projections[target] { updateAgent(target, projection: projection); emitHosts() }
    }
    func setLevel(_ level: CompanionPermissionLevel, target: CompanionTarget, clientCommandID: String) async throws {
        _ = try await execute(.setLevel(agentID: target.agentID, sessionID: try session(for: target), level: level.rawValue), id: clientCommandID, hostID: target.hostID)
    }
    func fullEvent(_ reference: CompanionEventReference, target: CompanionTarget) async throws -> AnnexFullEvent {
        guard capabilities[target.hostID]?.supportsFullEvents == true,
              let epoch = capabilities[target.hostID]?.epoch else {
            throw CompanionServiceError.unavailable("Reconnect to the latest computer to review this event in full.")
        }
        let generation = reviewGenerations[target.hostID]
        let result = try await transport(for: target.hostID).fullEvent(agentID: target.agentID, sessionID: reference.sessionID, sequence: reference.sequence)
        guard reviewGenerations[target.hostID] == generation, capabilities[target.hostID]?.epoch == epoch,
              result.event["type"] == reference.event["type"] else {
            throw CompanionServiceError.rejected("The computer connection changed. Fetch and review this request again.")
        }
        if result.event["type"]?.string == "permission_request" {
            guard let id = result.event["data"]?["requestId"]?.string,
                  let pending = pendingApproval(id, target: target), pending.eventReference == reference,
                  pending.resolution == .pending, projections[target]?.sessionID == reference.sessionID,
                  result.event["data"]?["options"] == reference.event["data"]?["options"] else {
                throw CompanionServiceError.rejected("This pending request changed. Refresh the conversation and review it again.")
            }
            fullReviews[target, default: [:]][id] = (reference, result.digest, epoch)
        }
        return result
    }
    private func pendingApproval(_ id: String, target: CompanionTarget) -> CompanionApproval? {
        projections[target]?.items.compactMap { if case .approval(let value) = $0, value.id == id { value } else { nil } }.first
    }
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {
        try await respond(to: approvalID, optionID: optionID, reviewedDigest: nil, target: target, clientCommandID: clientCommandID)
    }
    func respond(to approvalID: String, optionID: String, reviewedDigest: String?, target: CompanionTarget, clientCommandID: String) async throws {
        let sessionID = try session(for: target)
        let pending = pendingApproval(approvalID, target: target)
        if let reviewedDigest {
            guard let pending, pending.resolution == .pending,
                  pending.options.first(where: { $0.id == optionID })?.allows == true,
                  let review = fullReviews[target]?[approvalID], review.digest == reviewedDigest,
                  review.reference == pending.eventReference, review.epoch == capabilities[target.hostID]?.epoch,
                  review.reference.sessionID == sessionID else {
                throw CompanionServiceError.rejected("This review expired or the request changed. Fetch and review it again on this device.")
            }
        } else if let pending, pending.isIncomplete, pending.options.first(where: { $0.id == optionID })?.allows == true {
            throw CompanionServiceError.rejected("Review the full request before allowing it, or deny it here.")
        }
        do {
            _ = try await execute(.permission(agentID: target.agentID, sessionID: sessionID, requestID: approvalID, optionID: optionID, reviewedDigest: reviewedDigest), id: clientCommandID, hostID: target.hostID)
        } catch {
            fullReviews[target]?[approvalID] = nil
            throw error
        }
        fullReviews[target]?[approvalID] = nil
    }
    func answer(_ questionID: String, answers: [String: CompanionAnswer], target: CompanionTarget, clientCommandID: String) async throws {
        let values = answers.mapValues { answer -> AnnexJSON in
            switch answer {
            case .text(let value): .string(value)
            case .choices(let values): .array(values.map(AnnexJSON.string))
            }
        }
        _ = try await execute(.question(agentID: target.agentID, sessionID: try session(for: target), requestID: questionID, answers: values), id: clientCommandID, hostID: target.hostID)
    }
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt {
        let hostID = request.project.hostID
        let spawnKey = CompanionCommandKey(hostID: hostID, commandID: request.clientCommandID)
        let existingRequest = savedCommands[spawnKey] != nil || expiredCommandIDs.contains(spawnKey)
        if !existingRequest && (request.contractVersion != nil || request.access != nil || request.parentAgentID != nil) {
            guard request.contractVersion == 2, let read = quickSpawnReads[request.project], read.options.supportsQuickSpawnV2,
                  read.transportID == registeredTransportIDs[hostID], read.epoch == capabilities[hostID]?.epoch else {
                throw CompanionServiceError.rejected("Reload new agent options before choosing quick-agent Access or a parent.")
            }
            let parent = request.parentAgentID.flatMap { id in hosts[hostID]?.projects.first(where: { $0.id == request.project.projectID })?.agents.first(where: {
                $0.id.agentID == id && !$0.isQuick && !$0.isDispatcher
            }) }
            guard request.parentAgentID == nil || parent != nil else {
                throw CompanionServiceError.rejected("Choose an agent in this project on the selected computer.")
            }
            if let access = request.access {
                let provider = request.provider ?? parent?.orchestrator ?? read.options.defaultOrchestrator ?? ""
                guard read.options.accessChoices(for: provider).contains(where: { $0.id == access }) else {
                    throw CompanionServiceError.rejected("This CLI does not offer the selected Access. Reload new agent options.")
                }
            }
        }
        let receipt = try await execute(.spawn(projectID: request.project.projectID, prompt: request.prompt, model: request.model,
            orchestrator: request.provider, contractVersion: request.contractVersion, access: request.access?.rawValue,
            parentAgentID: request.parentAgentID), id: request.clientCommandID, hostID: hostID)
        let agentID = receipt.result?["id"]?.string ?? receipt.result?["agentId"]?.string
        if let agentID {
            rememberQuick(.object(["id": .string(agentID), "projectId": .string(request.project.projectID), "kind": .string("quick"),
                                   "name": receipt.result?["name"] ?? .string(agentID), "status": receipt.result?["state"] ?? .string("starting"),
                                   "prompt": .string(request.prompt)]), hostID: request.project.hostID)
        }
        await refresh(hostID: request.project.hostID, forceCatalogRead: true)
        return .init(clientCommandID: request.clientCommandID, agentTarget: agentID.map {
            .init(hostID: request.project.hostID, projectID: request.project.projectID, agentID: $0)
        })
    }
    func createOptions(for project: CompanionProjectTarget) async throws -> CompanionCreateOptions {
        // A reload immediately retires the prior authority, including while IO is suspended.
        let generation = UUID()
        quickSpawnReadGenerations[project] = generation
        quickSpawnReads[project] = nil
        let epoch = try requireControl(project.hostID).epoch
        let owner = registeredTransportIDs[project.hostID]
        do {
            let options = try CompanionCreateOptions(json: try await transport(for: project.hostID).read(.createOptions(projectID: project.projectID)))
            guard quickSpawnReadGenerations[project] == generation,
                  let owner, owner == registeredTransportIDs[project.hostID], epoch == capabilities[project.hostID]?.epoch else {
                throw CompanionServiceError.unavailable("The computer connection changed. Reload new agent options.")
            }
            quickSpawnReads[project] = QuickSpawnRead(options: options, epoch: epoch, transportID: owner)
            return options
        }
        catch let error as CompanionServiceError { throw error }
        catch { throw CompanionServiceError.unavailable(Self.agentReadError(error, subject: "new agent options")) }
    }
    /// Plain creation can return while its worktree is still being made. Managed creation returns sleeping;
    /// starting the agent is a separate command.
    func create(_ request: CompanionCreateRequest) async throws -> CompanionCreateReceipt {
        guard request.contextWindow == nil || request.managedSelection != nil else {
            throw CompanionServiceError.rejected(CompanionAgentCommandError.message(code: "managed_required", message: nil)!)
        }
        let orchestration = request.orchestrate.map { AnnexOrchestrationPatch(orchestrate: .set($0)) }
        let managedSelection: AnnexAgentCreate.ManagedSelection? = request.managedSelection.map {
            switch $0 { case .blank: .blank; case .template(let id): .template(id) }
        }
        let create = AnnexAgentCreate(projectID: request.project.projectID, name: request.name, color: request.color, orchestrator: request.orchestrator,
                                      model: request.model, useWorktree: request.useWorktree, mcpIDs: request.mcpIDs,
                                      orchestration: orchestration, access: request.access?.rawValue, managedSelection: managedSelection,
                                      contextWindow: request.contextWindow)
        let receipt = try await execute(.create(create), id: request.clientCommandID, hostID: request.project.hostID)
        guard let agentID = receipt.result?["agentId"]?.string else { throw CompanionServiceError.uncertain("The computer created the agent but didn't say which one. Check its agent list.") }
        await refresh(hostID: request.project.hostID, forceCatalogRead: true)
        let projectID = receipt.result?["projectId"]?.string ?? request.project.projectID
        return .init(target: .init(hostID: request.project.hostID, projectID: projectID, agentID: agentID),
                     isCreating: receipt.result?["state"]?.string == "creating",
                     contextWindow: .init(json: receipt.result?["contextWindow"], choice: request.contextWindowChoice))
    }
    func helperRouting(hostID: String, projectID: String? = nil, agentID: String? = nil) async throws -> CompanionHelperRouting {
        guard capabilities[hostID]?.supportsHelperRouting == true else { throw CompanionServiceError.unavailable("This computer does not offer plan limits or helper routing.") }
        let generation = eventGenerations[hostID]
        let revision = hosts[hostID]?.helperRoutingRevision
        let raw = try await transport(for: hostID).read(.helperRouting(projectID: projectID, agentID: agentID))
        try Task.checkCancellation()
        guard eventGenerations[hostID] == generation, capabilities[hostID]?.supportsHelperRouting == true else { throw CancellationError() }
        let page = try CompanionHelperRouting(json: raw)
        guard hosts[hostID]?.helperRoutingRevision == revision || hosts[hostID]?.helperRoutingRevision == page.revision else { throw CancellationError() }
        rememberHelperRouting(page, hostID: hostID)
        return page
    }
    func usageSummary(hostID: String, days: Int, refreshQuota: Bool) async throws -> CompanionUsageSummary? {
        let generation = eventGenerations[hostID]
        let raw = try await transport(for: hostID).readUsageSummary(days: days, refreshQuota: refreshQuota)
        try Task.checkCancellation()
        guard eventGenerations[hostID] == generation else { throw CancellationError() }
        guard let raw else { return nil }
        let summary = try CompanionUsageSummary(json: raw)
        guard summary.days == days else { throw AnnexTransportError.malformedResponse }
        return summary
    }
    func readActionsCatalog(hostID: String) async throws -> CompanionHostRead<CompanionActionsCatalog> {
        try await hostRead(hostID) { try await $0.readActionsCatalog() }
    }
    func readActionHistory(hostID: String, actionID: String) async throws -> CompanionHostRead<CompanionActionHistory> {
        try await hostRead(hostID) { try await $0.readActionHistory(actionID: actionID) }
    }
    func readProjectImports(hostID: String) async throws -> CompanionHostRead<[CompanionProjectImport]> {
        try await hostRead(hostID) { try await $0.readProjectImports() }
    }
    /// A reply from an earlier connection is dropped. A refusal is only this read's: it never changes the host's state.
    private func hostRead<Value: Sendable>(_ hostID: String, _ read: (any AnnexTransporting) async throws -> CompanionHostRead<Value>) async throws -> CompanionHostRead<Value> {
        let generation = eventGenerations[hostID]
        do {
            let result = try await read(transport(for: hostID))
            try Task.checkCancellation()
            guard eventGenerations[hostID] == generation else { throw CancellationError() }
            return result
        } catch let error as AnnexTransportError { throw CompanionServiceError.unavailable(Self.readableError(error)) }
    }
    private func rememberHelperRouting(_ page: CompanionHelperRouting, hostID: String) {
        guard hosts[hostID] != nil else { return }
        helperLabelsCache[hostID] = (page.revision, page.labels)
        hosts[hostID]?.helperRoutingRevision = page.revision
        hosts[hostID]?.helperRoutingLabels = page.labels
        emitHosts()
    }
    /// Applies cached labels at once; otherwise starts one background read. `helperRouting` drops a page from an older
    /// connection, a withdrawn capability or a revision that has since moved on, so a late reply cannot clobber newer labels.
    private func refreshHelperRoutingLabels(hostID: String) {
        guard capabilities[hostID]?.supportsHelperRouting == true else { cancelHelperLabels(hostID: hostID); return }
        let revision = hosts[hostID]?.helperRoutingRevision
        if let cached = helperLabelsCache[hostID], cached.revision == revision {
            cancelHelperLabels(hostID: hostID)
            hosts[hostID]?.helperRoutingLabels = cached.labels
            return
        }
        if let running = helperLabelTasks[hostID], running.revision == revision { return }
        cancelHelperLabels(hostID: hostID)
        let token = UUID()
        let task = Task { [weak self] in
            _ = try? await self?.helperRouting(hostID: hostID)
            if self?.helperLabelTasks[hostID]?.token == token { self?.helperLabelTasks[hostID] = nil }
        }
        helperLabelTasks[hostID] = (revision, token, task)
    }
    private func cancelHelperLabels(hostID: String) {
        helperLabelTasks.removeValue(forKey: hostID)?.task.cancel()
    }
    func settings(for target: CompanionTarget) async throws -> CompanionAgentSettings {
        _ = try requireControl(target.hostID)
        let owner = registeredTransportIDs[target.hostID]
        do {
            var settings = try CompanionAgentSettings(json: try await transport(for: target.hostID).read(.agentSettings(agentID: target.agentID)))
            if let policy = settings.executionPolicy, let owner, owner == registeredTransportIDs[target.hostID],
               capabilities[target.hostID]?.supportsCommandReceipts == true,
               capabilities[target.hostID]?.epoch == policy.epoch {
                let key = PolicyReadKey(target: target, handle: policy.expectedState)
                let sameHost = policyReads.filter { $0.key.target.hostID == target.hostID }
                if sameHost.count >= 16, let oldest = sameHost.min(by: { $0.value.receivedAt < $1.value.receivedAt })?.key {
                    policyReads[oldest] = nil
                }
                policyReads[key] = PolicyRead(policy: policy, sleeping: settings.sleeping, transportID: owner, receivedAt: Date())
            } else { settings.executionPolicy = nil }
            return settings
        }
        catch let error as CompanionServiceError { throw error }
        catch { throw CompanionServiceError.unavailable(Self.agentReadError(error)) }
    }
    func updateSettings(_ change: CompanionSettingsChange, target: CompanionTarget, clientCommandID: String) async throws -> CompanionAgentSettings {
        _ = try requireControl(target.hostID)
        guard !change.isEmpty else { throw CompanionServiceError.rejected("Nothing to change.") }
        let policyChange = change.sandbox != nil || change.approvalPolicy != nil
        if policyChange {
            let key = CompanionCommandKey(hostID: target.hostID, commandID: clientCommandID)
            guard savedCommands[key] == nil else {
                throw CompanionServiceError.uncertain("Check the previous policy request before submitting another edit.")
            }
            guard let expected = change.expectedState,
                  let read = policyReads[PolicyReadKey(target: target, handle: expected)], read.transportID == registeredTransportIDs[target.hostID],
                  capabilities[target.hostID]?.supportsCommandReceipts == true,
                  change.expectedState == read.policy.expectedState, change.executionPolicyEpoch == read.policy.epoch,
                  capabilities[target.hostID]?.epoch == read.policy.epoch,
                  (change.sandbox == nil || read.policy.sandbox.canEdit(sleeping: read.sleeping)),
                  (change.approvalPolicy == nil || read.policy.approvalPolicy.canEdit(sleeping: read.sleeping)) else {
                throw CompanionServiceError.rejected("Read the current computer settings before changing execution policy.")
            }
            // One original read may authorize one submit attempt. Ambiguity is resolved by GET only.
            policyReads[PolicyReadKey(target: target, handle: read.policy.expectedState)] = nil
            policyCommandOwners[key] = read.transportID
        }
        var permittedChange = change
        if let provider = change.orchestrator {
            let current = try await settings(for: target)
            guard provider == (current.orchestrator.value ?? current.resolvedOrchestrator) else {
                throw CompanionServiceError.rejected(CompanionProviderReason.message("provider_change_requires_preview"))
            }
            // A same-provider no-op may accompany unrelated edits. Never forward
            // its provider field: a race after this read must not become a switch.
            permittedChange.orchestrator = nil
            if permittedChange.isEmpty { return current }
        }
        if change.orchestration?.autoHelpers != nil, (capabilities[target.hostID]?.helperRouting?.modes.contains("auto") != true || capabilities[target.hostID]?.helperRouting?.scopes.contains("agent") != true) {
            throw CompanionServiceError.unavailable("This computer does not offer Auto provider.")
        }
        if policyChange {
            let key = CompanionCommandKey(hostID: target.hostID, commandID: clientCommandID)
            guard policyCommandOwners[key] == registeredTransportIDs[target.hostID],
                  capabilities[target.hostID]?.epoch == change.executionPolicyEpoch else {
                throw CompanionServiceError.rejected("The original computer changed. Read its settings before editing execution policy.")
            }
        }
        let receipt = try await execute(.update(AnnexAgentUpdate(agentID: target.agentID, change: permittedChange)), id: clientCommandID,
            hostID: target.hostID, expectedEpoch: policyChange ? change.executionPolicyEpoch : nil)
        if policyChange {
            let key = CompanionCommandKey(hostID: target.hostID, commandID: clientCommandID)
            guard policyCommandOwners[key] == registeredTransportIDs[target.hostID],
                  capabilities[target.hostID]?.epoch == change.executionPolicyEpoch else {
                throw CompanionServiceError.uncertain("The original computer changed before its policy could be confirmed. Check it before editing again.")
            }
            return try await confirmedPolicySettings(for: target)
        }
        // The receipt carries the saved settings, without the option lists; the sheet keeps the ones it shows.
        if let result = receipt.result, let saved = try? CompanionAgentSettings(json: result) { return saved }
        return try await settings(for: target)
    }
    private func confirmedPolicySettings(for target: CompanionTarget) async throws -> CompanionAgentSettings {
        do {
            let current = try await settings(for: target)
            guard current.executionPolicy != nil else { throw CompanionServiceError.uncertain("Current policy is not reported.") }
            return current
        } catch {
            throw CompanionServiceError.uncertain("The computer answered the request, but its current policy could not be confirmed. Check the computer before editing it again.")
        }
    }

    func checkExecutionPolicyUpdate(target: CompanionTarget, clientCommandID: String) async throws -> CompanionAgentSettings {
        let key = CompanionCommandKey(hostID: target.hostID, commandID: clientCommandID)
        guard let owner = policyCommandOwners[key], owner == registeredTransportIDs[target.hostID],
              let original = savedCommands[key], original.epoch == capabilities[target.hostID]?.epoch,
              !expiredCommandIDs.contains(key), case .update(let update) = original.kind,
              update.agentID == target.agentID, update.sandbox != nil || update.approvalPolicy != nil else {
            throw CompanionServiceError.uncertain("The original computer or policy request changed. Check the computer before editing again.")
        }
        let receipt: AnnexCommandReceipt
        do { receipt = try await transport(for: target.hostID).recoverCommandReceipt(original) }
        catch { throw CompanionServiceError.uncertain("The previous policy request is still unconfirmed. Check its outcome again.") }
        guard owner == registeredTransportIDs[target.hostID], original.epoch == capabilities[target.hostID]?.epoch else {
            throw CompanionServiceError.uncertain("The original computer connection changed. Check the computer before editing again.")
        }
        if let error = Self.receiptError(receipt) { throw error }
        return try await confirmedPolicySettings(for: target)
    }

    func answerHelperRequest(_ request: CompanionHelperRequest, approve: Bool, force: Bool, clientCommandID: String) async throws {
        let now = helperRequestClock.now()
        consumedHelperRequests.prune(at: now)
        guard !consumedHelperRequests.contains(request.requestKey) else { throw CompanionServiceError.rejected("This helper request has already been answered.") }
        let listed = hosts[request.hostID]?.helperRequests.first { $0.id == request.id }
        guard !request.isExpired(at: now), listed?.isExpired(at: now) != true else {
            throw CompanionServiceError.rejected("This helper request has expired.")
        }
        let kind: AnnexCommand.Kind = approve ? .helperApprove(requestID: request.id, force: force) : .helperDecline(requestID: request.id)
        let receipt = try await execute(kind, id: clientCommandID, hostID: request.hostID, validateReceipt: false)
        if approve, receipt.status == .rejected, ["no_valid_mapping", "auto_off", "no_candidate"].contains(receipt.error?.code ?? "") {
            consumedHelperRequests.record(request, listed: listed, at: helperRequestClock.now())
            hosts[request.hostID]?.helperRequests.removeAll { $0.id == request.id }
            emitHosts()
            throw CompanionHelperRequestConsumed(message: Self.rejectionMessage(receipt.error))
        }
        if let error = Self.receiptError(receipt) { throw error }
        // The desktop broadcasts a snapshot without it; mark this request instance consumed and drop it now
        // so neither an in-flight stale snapshot nor a buffered host report can re-enable a duplicate answer (#1237).
        consumedHelperRequests.record(request, listed: listed, at: helperRequestClock.now())
        hosts[request.hostID]?.helperRequests.removeAll { $0.id == request.id }
        emitHosts()
        if let warning = CompanionHelperStartWarning(json: receipt.result?["warning"]) { emit(.helperStartWarning(warning)) }
    }
    func answerGrantRequest(_ request: CompanionGrantRequest, answer: CompanionGrantRequest.Answer, clientCommandID: String) async throws {
        try await answerGrantRequest(request, answer: answer, updateMode: nil, clientCommandID: clientCommandID)
    }
    func answerGrantRequest(_ request: CompanionGrantRequest, answer: CompanionGrantRequest.Answer, updateMode: AnnexUpdateMode?, clientCommandID: String) async throws {
        guard try request.controlEpoch == requireControl(request.hostID).epoch else {
            throw CompanionServiceError.rejected("The computer restarted. Refresh and review the current request before answering.")
        }
        guard !request.isAppUpdate || request.update != nil else {
            throw CompanionServiceError.rejected("Refresh this computer's update request before answering it.")
        }
        guard (request.isAppUpdate && answer == .allowOnce) == (updateMode != nil) else {
            throw CompanionServiceError.rejected("Choose Restart now or When idle before allowing an update.")
        }
        guard !answer.allows || request.canAllowGrant else {
            throw CompanionGrantRequestError.refused(CompanionGrantRequestError.reviewUnavailableMessage)
        }
        if request.isAppUpdate, answer == .allowOnce { requestedUpdateVersions[request.hostID] = request.update?.version }
        let receipt = try await execute(.answerGrant(requestID: request.id, answer: answer, updateMode: updateMode,
                                                     reviewedDigest: request.digestToSend(for: answer)), id: clientCommandID, hostID: request.hostID, validateReceipt: false)
        guard capabilities[request.hostID]?.epoch == request.controlEpoch else {
            throw CompanionServiceError.rejected("The computer connection changed. Refresh and review the current request before answering.")
        }
        if request.isAppUpdate, receipt.status != .completed {
            requestedUpdateVersions[request.hostID] = nil
            await reconnect(hostID: request.hostID)
        }
        switch receipt.status {
        case .completed:
            dropGrantRequests([request.id], hostID: request.hostID)
        case .rejected where receipt.error?.code == "grant_request_not_found":
            // Expired, answered elsewhere, withdrawn, or not one this device may see.
            dropGrantRequests([request.id], hostID: request.hostID)
            throw CompanionGrantRequestError.gone(CompanionGrantRequestError.message(code: "grant_request_not_found", message: receipt.error?.message))
        case .rejected where receipt.error.map({ $0.code.hasPrefix("grant_") || ["review_unavailable", "invalid_review"].contains($0.code) }) == true:
            // Nothing changed; the request still waits.
            throw CompanionGrantRequestError.refused(CompanionGrantRequestError.message(code: receipt.error?.code ?? "", message: receipt.error?.message))
        default:
            if let error = Self.receiptError(receipt) { throw error }
        }
    }
    func answerDispatcherHelperPermission(_ permission: CompanionDispatcherHelperPermission, allow: Bool) async throws {
        _ = try requireControl(permission.hostID)
        // Helpers have no full-review route, so a cut request can't be reviewed here before allowing (#512).
        guard !allow || permission.canAllow else { throw CompanionServiceError.incompleteRepresentation(CompanionDispatcherHelperPermission.denyOnlyReason) }
        let desktop = try transport(for: permission.hostID)
        do {
            try await desktop.respondToHelperPermission(agentID: permission.agentID, requestID: permission.requestID, allow: allow)
        } catch let error as AnnexTransportError {
            switch error {
            case .rejected(status: 404, code: .some("request_not_found"), message: _):
                // Answered elsewhere, withdrawn, or the helper ended: drop it and read what still waits.
                dropDispatcherHelperPermission(permission)
                scheduleDispatcherHelperPermissionRead(hostID: permission.hostID)
                throw CompanionGrantRequestError.gone(CompanionGrantRequestError.goneMessage)
            case .rejected(status: 409, code: .some("incomplete_representation"), message: _):
                throw CompanionServiceError.incompleteRepresentation(CompanionDispatcherHelperPermission.denyOnlyReason)
            case .forbidden:
                // `agent_mismatch`: the request isn't this helper's any more. Read the current list.
                scheduleDispatcherHelperPermissionRead(hostID: permission.hostID)
                throw CompanionServiceError.rejected("The computer refused this answer. The request may have changed; check Needs you again.")
            default:
                throw CompanionServiceError.rejected(Self.readableError(error))
            }
        }
        dropDispatcherHelperPermission(permission)
        // The helper may already be waiting on its next request.
        scheduleDispatcherHelperPermissionRead(hostID: permission.hostID)
    }
    private func dropDispatcherHelperPermission(_ permission: CompanionDispatcherHelperPermission) {
        guard hosts[permission.hostID]?.dispatcherHelperPermissions.contains(where: { $0.slot == permission.slot }) == true else { return }
        hosts[permission.hostID]?.dispatcherHelperPermissions.removeAll { $0.slot == permission.slot }
        emitHosts()
    }
    private func applyDispatcherHelperPermissions(_ state: AnnexJSON, hostID: String, emit: Bool = true) {
        guard capabilities[hostID] != nil else {
            if hosts[hostID]?.dispatcherHelperPermissions.isEmpty == false {
                hosts[hostID]?.dispatcherHelperPermissions = []
                if emit { emitHosts() }
            }
            return
        }
        let permissions = CompanionDispatcherHelperPermission.list(from: state, hostID: hostID)
        guard hosts[hostID]?.dispatcherHelperPermissions != permissions else { return }
        hosts[hostID]?.dispatcherHelperPermissions = permissions
        if emit { emitHosts() }
    }
    /// Dispatcher helpers have no chat: their waiting permission requests come only from the bulk `agentState` read.
    /// A failed read keeps the last list.
    private func readDispatcherHelperPermissions(hostID: String) async {
        guard capabilities[hostID] != nil else {
            if hosts[hostID]?.dispatcherHelperPermissions.isEmpty == false {
                hosts[hostID]?.dispatcherHelperPermissions = []
                emitHosts()
            }
            return
        }
        guard !isSuspended, let transport = transports[hostID], let generation = eventGenerations[hostID] else { return }
        let read = UUID(), token = projectionOrder[hostID]?.token
        helperPermissionReads[hostID] = read
        guard let state = try? await transport.read(.agentState) else { return }
        guard !Task.isCancelled, helperPermissionReads[hostID] == read, projectionOrder[hostID]?.token == token,
              eventGenerations[hostID] == generation, !isSuspended, hosts[hostID] != nil,
              capabilities[hostID] != nil else { return }
        helperPermissionReads[hostID] = nil
        applyDispatcherHelperPermissions(state, hostID: hostID)
    }
    /// Hosts with a helper read already scheduled: a burst of permission events coalesces into one read, and an event
    /// during that read asks for exactly one more after it.
    private var helperPermissionReadsQueued: [String: (token: UUID, again: Bool)] = [:]
    private func scheduleDispatcherHelperPermissionRead(hostID: String) {
        guard capabilities[hostID] != nil else { return }
        if helperPermissionReadsQueued[hostID] != nil {
            helperPermissionReadsQueued[hostID]?.again = true
            return
        }
        let token = UUID()
        helperPermissionReadsQueued[hostID] = (token, false)
        Task { [weak self] in
            while let self, self.helperPermissionReadsQueued[hostID]?.token == token {
                await self.readDispatcherHelperPermissions(hostID: hostID)
                guard let queued = self.helperPermissionReadsQueued[hostID], queued.token == token else { return }
                guard queued.again else { self.helperPermissionReadsQueued.removeValue(forKey: hostID); return }
                self.helperPermissionReadsQueued[hostID]?.again = false
            }
        }
    }
    func requestAppUpdate(hostID: String, clientCommandID: String) async throws {
        try await appUpdateCommand(.requestAppUpdate, hostID: hostID, id: clientCommandID)
    }
    func cancelAppUpdate(hostID: String, requestID: String, clientCommandID: String) async throws {
        try await appUpdateCommand(.cancelAppUpdate(requestID: requestID), hostID: hostID, id: clientCommandID)
    }
    func checkAppUpdate(hostID: String, clientCommandID: String) async throws {
        let epoch = try requireControl(hostID).epoch
        let generation = eventGenerations[hostID]
        let key = CompanionCommandKey(hostID: hostID, commandID: clientCommandID)
        let revision = appUpdateCheckRevisions[key] ?? hosts[hostID]?.appUpdateRevision
        appUpdateCheckRevisions[key] = revision
        let receipt = try await execute(.checkAppUpdate, id: clientCommandID, hostID: hostID, validateReceipt: false)
        guard eventGenerations[hostID] == generation, capabilities[hostID]?.epoch == epoch else {
            throw CompanionServiceError.rejected("The computer connection changed. Refresh its update status.")
        }
        if receipt.error?.code == "update_check_running" {
            throw CompanionAppUpdateCheckRunning(message: receipt.error?.message ?? "An update check is already running.")
        }
        if let error = Self.receiptError(receipt) { throw error }
        guard let result = receipt.result else { throw AnnexTransportError.malformedResponse }
        _ = try result.decode(AnnexAppUpdate.self)
        if hosts[hostID]?.appUpdateRevision == revision {
            applyAppUpdate(result, hostID: hostID)
            emitHosts()
        }
    }
    private func appUpdateCommand(_ kind: AnnexCommand.Kind, hostID: String, id: String) async throws {
        let receipt = try await execute(kind, id: id, hostID: hostID, validateReceipt: false)
        if let error = Self.receiptError(receipt) {
            await reconnect(hostID: hostID)
            throw error
        }
        // Events can precede this receipt. Never replace newer status with its older request result.
    }
    private func dropGrantRequests(_ ids: [String], hostID: String) {
        resolvedGrantRequests[hostID, default: []].formUnion(ids)
        guard hosts[hostID]?.grantRequests.contains(where: { ids.contains($0.id) }) == true else { return }
        hosts[hostID]?.grantRequests.removeAll { ids.contains($0.id) }
        emitHosts()
    }
    /// The snapshot's `grantRequests`, oldest first. An empty list means none are offered here. An entry without an id, a known kind, a project or an agent is skipped.
    /// A request without an `answers` list takes its kind's: Allow once and Decline for a call, a lasting Allow and Decline for a grant.
    nonisolated static func grantRequests(from value: AnnexJSON, hostID: String, epoch: String? = nil) -> [CompanionGrantRequest] {
        Optional(value).arrayValue.compactMap { item -> CompanionGrantRequest? in
            guard let id = item["requestId"]?.string, !id.isEmpty, let kind = item["kind"]?.string.flatMap(CompanionGrantRequest.Kind.init(rawValue:)),
                  let projectID = item["projectId"]?.string, let agentID = item["agent"]?["agentId"]?.string else { return nil }
            func text(_ key: String) -> String? { item[key]?.string.flatMap { $0.isEmpty ? nil : $0 } }
            let labels = item["actionLabels"].arrayValue.compactMap(\.string)
            func review(_ key: String) -> AnnexJSON? { CompanionGrantReview.present(item[key]) }
            let unavailable = item["reviewUnavailable"].boolValue
            var answers = item["answers"].arrayValue.compactMap { $0.string.flatMap(CompanionGrantRequest.Answer.init(rawValue:)) }
            if item["answers"] == nil, !unavailable, review("fileOfferOutcome") == nil {
                answers = kind == .call ? [.allowOnce, .decline] : [.allowLasting, .decline]
            }
            let summary = text("summary") ?? (labels.isEmpty ? "Asks for a Clubhouse permission." : "Asks for \(labels.joined(separator: ", ")).")
            return .init(id: id, hostID: hostID, projectID: projectID, kind: kind, agentID: agentID,
                         agentName: item["agent"]?["name"]?.string.flatMap { $0.isEmpty ? nil : $0 } ?? agentID,
                         actionLabels: labels, whereLabel: text("where"), toolName: text("toolName"), summary: summary,
                         detail: text("detail"), arguments: text("arguments"), reason: text("reason"), allowEffect: text("allowEffect"),
                         requestedAt: item["requestedAt"].flatMap(date(from:)), expiresAt: item["expiresAt"].flatMap(date(from:)), answers: answers,
                         update: try? item["update"]?.decode(AnnexUpdateReview.self), controlEpoch: epoch,
                         actions: item["actions"].arrayValue.compactMap(\.string), details: item["details"]?.string, rawArguments: item["arguments"]?.string,
                         reviewUnavailable: unavailable, reviewUnavailableReason: text("reviewUnavailableReason"),
                         originMachine: item["origin"]?["machine"]?.string, originName: item["origin"]?["name"]?.string,
                         originRequestID: item["origin"]?["requestId"]?.string,
                         deleteReview: review("deleteReview"), remoteCreateReview: review("remoteCreateReview"),
                         browserEvaluateReview: review("browserEvaluateReview"), grantChangeReview: review("grantChangeReview"),
                         importReview: review("importReview"), agentReview: review("agentReview"),
                         fileOfferReview: review("fileOfferReview"), fileOfferOutcome: review("fileOfferOutcome"))
        }
    }
    /// The snapshot's `helperRequests`. An entry without an id, kind, project or requester is skipped.
    nonisolated static func helperRequests(from value: AnnexJSON, hostID: String) -> [CompanionHelperRequest] {
        Optional(value).arrayValue.compactMap { item -> CompanionHelperRequest? in
            guard let id = item["requestId"]?.string, let kind = item["kind"]?.string.flatMap(CompanionHelperRequest.Kind.init(rawValue:)),
                  let projectID = item["projectId"]?.string, let requesterID = item["requester"]?["agentId"]?.string else { return nil }
            let helperID = item["helper"]?["agentId"]?.string
            if kind == .dispose && helperID == nil { return nil }
            let helperName = item["helper"]?["name"]?.string ?? helperID ?? "a helper"
            let requesterName = item["requester"]?["name"]?.string ?? "An orchestrator"
            var dispose: CompanionHelperRequest.Dispose?
            if kind == .dispose, let facts = item["dispose"] {
                func count(_ key: String) -> Int? { facts[key]?.int }
                let checkError = facts["checkError"]?.string
                dispose = .init(uncommittedFiles: count("uncommittedFiles") ?? 0, unpushedCommits: count("unpushedCommits") ?? 0,
                                unmergedCommits: count("unmergedCommits"), checkError: checkError, forceRequested: facts["forceRequested"].boolValue,
                                workAtRisk: facts["workAtRisk"].boolValue, canDispose: facts["canDispose"].map { Optional($0).boolValue } ?? (checkError == nil))
            } else if kind == .dispose {
                // Without the facts the phone can't show what would be lost: only Decline.
                dispose = .init(canDispose: false)
            }
            let summary = item["summary"]?.string ?? (kind == .start ? "Wants to start the helper \(helperName)" : "\(requesterName) asked to dispose this helper.")
            return .init(id: id, hostID: hostID, projectID: projectID, kind: kind, requesterID: requesterID, requesterName: requesterName,
                         helperID: helperID, helperName: helperName, requestedAt: item["requestedAt"].flatMap(date(from:)),
                         expiresAt: item["expiresAt"].flatMap(date(from:)), summary: summary,
                         task: item["start"]?["task"]?.string, requestedRouting: CompanionRequestedRouting(json: item["requestedRouting"]), startWarning: CompanionHelperStartWarning(json: item["startWarning"]), dispose: dispose)
        }
    }
    func terminal(_ scope: CompanionTerminalScope) throws -> any CompanionTerminalChannel {
        guard let support = hosts[scope.hostID]?.terminal, support.allows(scope) else {
            throw CompanionServiceError.unavailable(CompanionTerminalAvailability.notOffered)
        }
        return CompanionLiveTerminalChannel(transport: try transport(for: scope.hostID), scope: scope)
    }
    nonisolated static func terminalSupport(_ capabilities: AnnexCapabilities?) -> CompanionTerminalSupport? {
        guard let capabilities, capabilities.supportsTerminal, let terminal = capabilities.terminal else { return nil }
        return .init(projectShell: terminal.projectShell, agentShell: terminal.agentShell, agentAttach: terminal.agentAttach)
    }
    func changes(for project: CompanionProjectTarget) async throws -> CompanionChanges {
        do { return try CompanionChanges(json: try await transport(for: project.hostID).read(.gitStatus(projectID: project.projectID))) }
        catch let error as CompanionServiceError { throw error }
        catch { throw CompanionServiceError.unavailable(Self.changesReadError(error)) }
    }
    func diff(of file: CompanionChangedFile, in project: CompanionProjectTarget) async throws -> CompanionFileDiff {
        let json: AnnexJSON
        do { json = try await transport(for: project.hostID).read(.gitDiff(projectID: project.projectID, filePath: file.path, staged: file.diffsStaged)) }
        catch { throw CompanionServiceError.unavailable(Self.changesReadError(error)) }
        guard let original = json["original"]?.string, let modified = json["modified"]?.string else {
            throw CompanionServiceError.unavailable("The computer sent a diff this device can't read.")
        }
        // Whole files: work out the lines away from the main actor.
        let deleted = file.status == .deleted
        return await Task.detached(priority: .userInitiated) {
            CompanionFileDiff.make(path: file.path, original: original, modified: deleted ? nil : modified)
        }.value
    }
    static func changesReadError(_ error: Error) -> String {
        switch error as? AnnexTransportError {
        case .rejected(_, _, let message?): message
        case .responseTooLarge: "This file is too large to show on your device."
        case .rejected(404, _, _): "The computer no longer has this project."
        case .rejected(500, _, _): "The computer couldn't read this project's changes."
        default: readableError(error)
        }
    }
    func setProject(_ project: CompanionProjectTarget, pinned: Bool, clientCommandID: String) async throws -> CompanionProjectState {
        try await setProjectState(.setProjectPinned(projectID: project.projectID, pinned: pinned), project: project, id: clientCommandID)
    }
    func setProject(_ project: CompanionProjectTarget, inactive: Bool, clientCommandID: String) async throws -> CompanionProjectState {
        try await setProjectState(.setProjectInactive(projectID: project.projectID, inactive: inactive), project: project, id: clientCommandID)
    }
    /// Clears a presentation here at once, then tells the desktop, which clears it on every paired phone. Sent on tap
    /// and on dismiss. A desktop without the command only loses it here.
    func dismissArtifactPresentation(_ presentation: CompanionArtifactPresentation, clientCommandID: String) async throws {
        let hostID = presentation.hostID
        // Cleared and recorded before any wait: a second Open or Dismiss of the same presentation sends nothing.
        let first = tombstoneArtifactPresentation(presentation.id, hostID: hostID)
        if hosts[hostID]?.artifactPresentations.contains(where: { $0.id == presentation.id }) == true {
            hosts[hostID]?.artifactPresentations.removeAll { $0.id == presentation.id }
            emitHosts()
        }
        guard first, let caps = capabilities[hostID], caps.supportsArtifactPresentations,
              caps.commands.contains(AnnexAgentArtifact.Presentation.dismissCommand) else { return }
        _ = try await execute(.dismissArtifactPresentation(agentID: presentation.entry.agentId, presentationID: presentation.id),
                              id: clientCommandID, hostID: hostID)
    }
    /// Records a cleared presentation under the current epoch. False when it was already recorded.
    private func tombstoneArtifactPresentation(_ id: String, hostID: String) -> Bool {
        let epoch = snapshotEpochs[hostID] ?? capabilities[hostID]?.epoch
        var entry = dismissedArtifactPresentations[hostID] ?? (epoch, [])
        if let epoch, entry.epoch != epoch { entry = (epoch, []) }
        let inserted = entry.ids.insert(id).inserted
        dismissedArtifactPresentations[hostID] = entry
        return inserted
    }
    /// The cleared presentations that still apply under `epoch`. A different epoch retires them.
    private func dismissedArtifactPresentationIDs(hostID: String, epoch: String?) -> Set<String> {
        guard let entry = dismissedArtifactPresentations[hostID] else { return [] }
        if let epoch, let recorded = entry.epoch, recorded != epoch {
            dismissedArtifactPresentations[hostID] = nil
            return []
        }
        return entry.ids
    }
    func dismissFinishedQuick(_ target: CompanionTarget, clientCommandID: String) async throws -> [CompanionFinishedRun] {
        try await changeFinishedQuick(.dismissFinishedQuick(projectID: target.projectID, agentID: target.agentID),
                                      project: .init(hostID: target.hostID, projectID: target.projectID), id: clientCommandID)
    }
    func clearFinishedQuick(_ project: CompanionProjectTarget, clientCommandID: String) async throws -> [CompanionFinishedRun] {
        try await changeFinishedQuick(.clearFinishedQuick(projectID: project.projectID), project: project, id: clientCommandID)
    }
    private func changeFinishedQuick(_ kind: AnnexCommand.Kind, project: CompanionProjectTarget, id: String) async throws -> [CompanionFinishedRun] {
        let receipt = try await execute(kind, id: id, hostID: project.hostID)
        // The reply is the project's list after the change; a fresh snapshot follows.
        guard let list = receipt.result?["finishedQuickAgents"], case .array = list else {
            throw CompanionServiceError.uncertain("The computer took the change but didn't confirm it. It will show when the computer next updates.")
        }
        let runs = CompanionFinishedRun.desktopList(list, project: project)
        if hosts[project.hostID]?.finishedQuickAgents != nil { hosts[project.hostID]?.finishedQuickAgents?[project.projectID] = runs; emitHosts() }
        return runs
    }
    private func setProjectState(_ kind: AnnexCommand.Kind, project: CompanionProjectTarget, id: String) async throws -> CompanionProjectState {
        let snapshotRevision = hosts[project.hostID]?.projectStateRevision
        let receipt = try await execute(kind, id: id, hostID: project.hostID)
        // The receipt fills the gap before a snapshot. A snapshot applied during the HTTP request
        // is authoritative even if this older receipt arrives later on its separate connection.
        guard let state = CompanionProjectState(json: receipt.result) else {
            throw CompanionServiceError.uncertain("The computer took the change but didn't confirm it. It will show when the computer next updates.")
        }
        if hosts[project.hostID]?.projectState != nil,
           hosts[project.hostID]?.projectStateRevision == snapshotRevision {
            hosts[project.hostID]?.projectState?[project.projectID] = state; emitHosts()
        }
        return state
    }
    nonisolated static func idleDays(from value: AnnexJSON?) -> Int? { value?.int }
    /// `subject` names what was read, as the screen calls it: "settings", or "new agent options".
    static func agentReadError(_ error: Error, subject: String = "settings") -> String {
        switch error as? AnnexTransportError {
        case .rejected(_, _, let message?): message
        case .rejected(404, let code?, _): CompanionAgentCommandError.message(code: code, message: nil) ?? readableError(error)
        case .malformedResponse: "The computer sent \(subject) this device can't read. Updating the computer may help."
        default: readableError(error)
        }
    }
    /// The person asked (Retry, pull to refresh): show Connecting for a fresh brief period, even if it had settled.
    func reconnect(hostID: String) async {
        guard !Task.isCancelled, !isSuspended, transports[hostID] != nil else { return }
        endReconnectPresentation(hostID: hostID)
        beginReconnectPresentation(hostID: hostID)
        await reopenConnection(hostID: hostID)
    }
    /// Replaces the connection without changing how a settled host is shown. Once the old connection is given up the
    /// replacement always finishes, even if the caller is cancelled (a pull to refresh whose screen closed): stopping
    /// halfway would leave no event subscription and no retry loop. Suspension and newer connections still end it.
    private func reopenConnection(hostID: String) async {
        let detailedStart = CompanionDetailedPerformance.begin(); CompanionDetailedPerformance.refresh(.reconnect, .started)
        defer { CompanionDetailedPerformance.refresh(.reconnect, .completed, since: detailedStart) }
        guard !Task.isCancelled, !isSuspended, let transport = transports[hostID] else { return }
        invalidateEvents(hostID: hostID)
        let generation = UUID()
        eventGenerations[hostID] = generation
        await Task { await self.replaceConnection(transport, hostID: hostID, generation: generation) }.value
    }
    private func replaceConnection(_ transport: any AnnexTransporting, hostID: String, generation: UUID) async {
        guard !isSuspended, eventGenerations[hostID] == generation else { return }
        await transport.disconnect()
        guard !isSuspended, eventGenerations[hostID] == generation else { return }
        guard let subscription = await subscribe(to: transport, hostID: hostID),
              !isSuspended, eventGenerations[hostID] == subscription else { return }
        do { try await transport.connect(resumingFrom: appliedPoints[hostID]) }
        catch {
            guard !isSuspended, eventGenerations[hostID] == subscription else { return }
            endReconnectPresentation(hostID: hostID)
            setUnavailable(.failed(Self.readableError(error)), hostID: hostID); emitHosts()
        }
    }

    // MARK: Brief reconnect, then settled offline

    /// Starts the brief period if this host isn't already in one. A route change mid-way doesn't extend it.
    private func beginReconnectPresentation(hostID: String) {
        guard reconnects[hostID] == nil else { return }
        var presentation = ReconnectPresentation()
        presentation.deadline = reconnectClock.after(briefReconnectLimit) { [weak self] in self?.settleOffline(hostID: hostID) }
        reconnects[hostID] = presentation
    }
    private func endReconnectPresentation(hostID: String) {
        reconnects.removeValue(forKey: hostID)?.deadline?.cancel()
    }
    /// Suspended: nothing is being tried. A settled host resumes silently; any other gets a fresh brief period.
    private func pauseReconnectPresentation(hostID: String) {
        if reconnects[hostID]?.isSettled == true { reconnects[hostID]?.isProbing = false }
        else { endReconnectPresentation(hostID: hostID) }
    }
    /// The brief period is over. While a connection is synchronizing only the bookkeeping changes: that is real
    /// progress, and reaching `.connected` ends this presentation.
    private func settleOffline(hostID: String) {
        guard reconnects[hostID]?.isSettled == false else { return }
        reconnects[hostID]?.deadline?.cancel()
        reconnects[hostID]?.deadline = nil
        reconnects[hostID]?.isSettled = true
        guard let connection = hosts[hostID]?.connection, connection == .connecting || connection == .reconnecting else { return }
        // The transport may still be inside its first attempt, whose `.connecting` was already reported.
        reconnects[hostID]?.isProbing = connection == .connecting
        setUnavailable(.offline, hostID: hostID)
        emit(.resyncRequired(hostID: hostID))
        emitHosts()
    }
    /// Every path off a live connection goes through here, so last-seen is stamped exactly as it ends.
    private func setUnavailable(_ connection: CompanionConnection, hostID: String) {
        guard let host = hosts[hostID] else { return }
        if host.connection == .connected || host.connection == .synchronizing || host.catalogRefreshFailed {
            let now = reconnectClock.now()
            hosts[hostID]?.lastSeen = now
            lastSeenCache.remember(hostID: hostID, date: now)
        }
        hosts[hostID]?.connection = connection
    }
    /// Another computer's presence report can know a later time than this device does.
    private func applyReportedLastSeen(_ presence: CompanionDispatcherPresence?) {
        for remote in presence?.remotes ?? [] {
            let id = remote.machineId.lowercased()
            guard let host = hosts[id], !host.connection.canOperate,
                  let reported = CompanionLastSeen.date(presence: remote.lastSeen) else { continue }
            let seen = min(reported, reconnectClock.now())
            guard host.lastSeen.map({ seen > $0 }) ?? true else { continue }
            hosts[id]?.lastSeen = seen
            lastSeenCache.remember(hostID: id, date: seen)
        }
    }
    /// Re-pairing keeps navigation identities but cannot retain the previous pairing's chrome.
    /// Invalidate the old subscription before an awaited replacement registration can yield.
    func clearAppearance(hostID: String) {
        invalidateEvents(hostID: hostID)
        forgetResumption(hostID: hostID)
        chatBases = chatBases.filter { $0.key.hostID != hostID }
        appearanceCache.remove(hostID: hostID)
        iconCatalog.removeValue(forKey: hostID)
        lastCatalog.removeValue(forKey: hostID)
        if case .object(var dispatcher)? = dispatcherCatalog[hostID], let agent = dispatcher["agent"] {
            dispatcher["agent"] = Self.clearingCatalogAppearance(agent)
            dispatcherCatalog[hostID] = .object(dispatcher)
        }
        if case .object(let projects)? = quickCatalog[hostID] {
            quickCatalog[hostID] = .object(projects.mapValues { value in
                guard case .array(let agents) = value else { return value }
                return .array(agents.map(Self.clearingCatalogAppearance))
            })
        }
        guard var host = hosts[hostID] else { return }
        host.theme = nil
        for project in host.projects.indices {
            host.projects[project].icon = nil
            host.projects[project].color = nil; host.projects[project].emoji = nil
            for agent in host.projects[project].agents.indices {
                host.projects[project].agents[agent].icon = nil
                host.projects[project].agents[agent].color = nil; host.projects[project].agents[agent].emoji = nil
            }
        }
        host.dispatcher?.agent?.icon = nil
        host.dispatcher?.agent?.color = nil; host.dispatcher?.agent?.emoji = nil
        hosts[hostID] = host
        emitHosts()
    }

    /// Retain source identity/status while retiring the previous pairing's visual identity.
    nonisolated private static func clearingCatalogAppearance(_ value: AnnexJSON) -> AnnexJSON {
        guard case .object(var fields) = value else { return value }
        for key in ["color", "emoji", "icon"] { fields.removeValue(forKey: key) }
        return .object(fields)
    }

    func remove(hostID: String) {
        registrationIntents.removeValue(forKey: hostID)
        consumedHelperRequests.remove(hostID: hostID)
        dismissedArtifactPresentations.removeValue(forKey: hostID)
        roleOperations = roleOperations.filter { $0.key.hostID != hostID }
        workflowOperations = workflowOperations.filter { $0.key.hostID != hostID }
        policyReads = policyReads.filter { $0.key.target.hostID != hostID }
        quickSpawnReads = quickSpawnReads.filter { $0.key.hostID != hostID }
        quickSpawnReadGenerations = quickSpawnReadGenerations.filter { $0.key.hostID != hostID }
        streamDiagnostics.remove(hostID: hostID)
        invalidateEvents(hostID: hostID)
        forgetResumption(hostID: hostID)
        chatBases = chatBases.filter { $0.key.hostID != hostID }
        chatBreaks.removeValue(forKey: hostID)
        stopWatchingForStall(hostID: hostID)
        transportLeases.removeValue(forKey: hostID)?.retire()
        transports.removeValue(forKey: hostID)
        registeredTransportIDs.removeValue(forKey: hostID)
        voicePairings.removeValue(forKey: hostID)
        networkPathDeliveries.removeValue(forKey: hostID)
        leaseRequests.removeValue(forKey: hostID)
        hosts.removeValue(forKey: hostID)
        capabilities.removeValue(forKey: hostID)
        knownCapabilities.remove(hostID)
        quickCatalog.removeValue(forKey: hostID)
        lastCatalog.removeValue(forKey: hostID)
        catalogPatches.removeValue(forKey: hostID)
        partialCatalogs.remove(hostID)
        pendingCatalogRebuilds.remove(hostID)
        needsCatchUp.remove(hostID)
        buffers = buffers.filter { $0.key.hostID != hostID }
        bufferHostSequences = bufferHostSequences.filter { $0.key.hostID != hostID }
        historyGenerations = historyGenerations.filter { $0.key.hostID != hostID }
        readOnly = readOnly.filter { $0.hostID != hostID }
        helperLabelsCache.removeValue(forKey: hostID)
        historyReadTokens.removeValue(forKey: hostID)
        windowsHosts.remove(hostID)
        iconCatalog.removeValue(forKey: hostID)
        appearanceCache.remove(hostID: hostID)
        endReconnectPresentation(hostID: hostID)
        lastSeenCache.remove(hostID: hostID)
        Task { await iconStore.remove(host: hostID) }
        dispatcherCatalog.removeValue(forKey: hostID)
        dispatcherEnabled.removeValue(forKey: hostID)
        dispatcherVoiceCallActive.removeValue(forKey: hostID)
        dispatcherVoiceUpdateSequence.removeValue(forKey: hostID)
        requestedUpdateVersions.removeValue(forKey: hostID)
        appUpdateCheckRevisions = appUpdateCheckRevisions.filter { $0.key.hostID != hostID }
        snapshotEpochs.removeValue(forKey: hostID)
        updateEpochChanged.remove(hostID)
        projections = projections.filter { $0.key.hostID != hostID }
        projectionOrder.removeValue(forKey: hostID)
        emitHosts()
    }
    func suspend() async {
        let generation = UUID()
        lifecycleGeneration = generation
        isSuspended = true
        statusRefreshesPaused = false // Disconnecting drops the ones held.
        for (id, transport) in Array(transports) {
            invalidateEvents(hostID: id)
            stopWatchingForStall(hostID: id)
            clearDispatcherVoiceCallActive(hostID: id)
            pauseReconnectPresentation(hostID: id)
            setUnavailable(.offline, hostID: id)
            emit(.resyncRequired(hostID: id))
            await transport.disconnect()
            // A foreground return may have already reconnected the remaining computers.
            guard lifecycleGeneration == generation, isSuspended else { return }
        }
        emitHosts()
    }
    func shutdown() async {
        // Retire held admissions before suspension can yield, and any started during it.
        registrationIntents.removeAll()
        await suspend()
        registrationIntents.removeAll()
        for lease in transportLeases.values { lease.retire() }
        transportLeases.removeAll()
        transports.removeAll()
        registeredTransportIDs.removeAll()
        voicePairings.removeAll()
        networkPathDeliveries.removeAll()
        leaseRequests.removeAll()
        capabilities.removeAll()
        savedCommands.removeAll()
        policyReads.removeAll(); policyCommandOwners.removeAll()
        roleReadProofs.removeAll(); roleReadGenerations.removeAll(); roleOperations.removeAll()
        handoffListGenerations.removeAll(); handoffChoices.removeAll(); handoffChoiceGenerations.removeAll(); workflowOperations.removeAll()
        quickSpawnReads.removeAll(); quickSpawnReadGenerations.removeAll()
        expiredCommandIDs.removeAll()
        requestedUpdateVersions.removeAll()
        updateEpochChanged.removeAll()
        snapshotEpochs.removeAll()
        projectionOrder.removeAll()
        for id in Array(hosts.keys) { forgetResumption(hostID: id) }
        chatBases.removeAll()
        appUpdateCheckRevisions.removeAll()
        resolvedGrantRequests.removeAll()
        dismissedArtifactPresentations.removeAll()
        dispatcherVoiceCallActive.removeAll()
        dispatcherVoiceUpdateSequence.removeAll()
        for id in hosts.keys {
            hosts[id]?.dispatcher?.voiceCallActive = false
            hosts[id]?.appUpdate = nil
            hosts[id]?.appUpdateError = nil
            hosts[id]?.appUpdateOutcome = nil
            hosts[id]?.controlEpoch = nil
            hosts[id]?.grantRequests.removeAll()
            hosts[id]?.artifactPresentations.removeAll()
            hosts[id]?.dispatcherHelperPermissions.removeAll()
        }
        emitHosts()
    }
    func resume() async {
        guard !Task.isCancelled else { return }
        let generation = UUID()
        lifecycleGeneration = generation
        isSuspended = false
        resumeStatusRefreshes() // Still paused if leaving cut an earlier resume short.
        let reconnected = await prepareResume?() ?? []
        // Computers reconnect side by side, each on the route it last used: none waits on another's reads, socket or
        // route search (#1097). One whose route doesn't answer soon looks for another on its own.
        guard !Task.isCancelled, !isSuspended, lifecycleGeneration == generation else { return }
        let reconnects = transports.keys.filter { !reconnected.contains($0) }.map { id in
            Task { [weak self] in
                guard let self, !Task.isCancelled, !self.isSuspended, self.lifecycleGeneration == generation else { return }
                self.watchForStall(hostID: id)
                await self.reopenConnection(hostID: id)
            }
        }
        await withTaskCancellationHandler {
            for reconnect in reconnects { await reconnect.value }
        } onCancel: {
            for reconnect in reconnects { reconnect.cancel() }
        }
    }

    // MARK: Background grace window

    /// The computer's "Controlled by" lock lasts as long as the lease, even after the socket closes, so the lease only
    /// just outlasts the window.
    static let graceLease: Duration = CompanionLifecycle.defaultGraceDuration + .seconds(5)
    /// The app left, but every connection stays open for a short while. Only work that can wait stops. A desktop that
    /// can (`backgroundLease`) holds its events until the return. A return after `suspend()` still names the last event
    /// applied, with or without a lease.
    func beginGrace() {
        statusRefreshesPaused = true
        for id in Array(trailingStatusRefresh.keys) { armStatusRefresh(hostID: id) }
        for (id, transport) in transports {
            let previous = leaseRequests[id]
            leaseRequests[id] = Task { [weak self] in
                await previous?.value
                guard self?.statusRefreshesPaused == true else { return } // Back, or suspended, already.
                _ = await transport.beginBackgroundLease(Self.graceLease)
            }
        }
        onGraceTransition?(.began)
    }
    /// The app came back inside the window. Side by side, each connected computer is asked once whether it still answers
    /// and reconnected only if it doesn't. One that is offline, failed or waiting to retry is tried again now, as after
    /// any return. One already connecting or loading is left alone: starting over would only throw its progress away.
    func returnFromGrace() async {
        guard !Task.isCancelled, !isSuspended else { return }
        resumeStatusRefreshes()
        onGraceTransition?(.returned)
        let returns = transports.keys.map { id in
            Task { [weak self] in _ = await self?.reconnectUnlessAnswering(hostID: id) }
        }
        await withTaskCancellationHandler {
            for host in returns { await host.value }
        } onCancel: {
            for host in returns { host.cancel() }
        }
    }
    private func reconnectUnlessAnswering(hostID: String) async {
        guard let transport = transports[hostID] else { return }
        let generation = eventGenerations[hostID]
        // Whatever the host shows: one still loading may be holding events too.
        await leaseRequests[hostID]?.value
        guard !Task.isCancelled, !isSuspended else { return }
        _ = await transport.resumeForeground()
        switch hosts[hostID]?.connection {
        case .connected: if await transport.probeLiveness(timeout: .seconds(2)) { return }
        case .offline, .failed, .reconnecting: break
        case .connecting, .synchronizing, nil: return
        }
        // Left again, or something newer already replaced this connection.
        guard !Task.isCancelled, !isSuspended, eventGenerations[hostID] == generation else { return }
        watchForStall(hostID: hostID)
        await reopenConnection(hostID: hostID)
    }

    // MARK: Network path

    /// Tells every computer's connection about the phone's current network path.
    func updateNetworkPath(_ path: AnnexNetworkPathSnapshot) {
        networkPath = path
        for (id, transport) in transports { deliver(path, to: transport, hostID: id) }
    }
    private func deliver(_ path: AnnexNetworkPathSnapshot, to transport: any AnnexTransporting, hostID: String) {
        let previous = networkPathDeliveries[hostID]
        networkPathDeliveries[hostID] = Task {
            await previous?.value
            await transport.updateNetworkPath(path)
        }
    }

    // MARK: Route failover

    /// Whether this host is still waiting for its route to answer, so moving it to another can't interrupt a
    /// connection that is up or loading.
    func awaitsRoute(hostID: String) -> Bool {
        guard !isSuspended, transports[hostID] != nil, let host = hosts[hostID] else { return false }
        return host.connection != .synchronizing && !host.connection.canOperate
    }
    private func watchForStall(hostID: String) {
        stopWatchingForStall(hostID: hostID)
        connectStallTasks[hostID] = connectFailoverClock.after(connectFailoverGrace) { [weak self] in
            guard let self else { return }
            self.connectStallTasks.removeValue(forKey: hostID)
            if self.awaitsRoute(hostID: hostID) { self.onConnectStalled?(hostID) }
        }
    }
    private func stopWatchingForStall(hostID: String) {
        connectStallTasks.removeValue(forKey: hostID)?.cancel()
    }

    private func clearFullReviews(hostID: String) {
        fullReviews = fullReviews.filter { $0.key.hostID != hostID }
        reviewGenerations[hostID] = UUID()
    }
    private func takeBufferedChat(for target: CompanionTarget) -> [(event: AnnexJSON, hostSequence: Int64?)] {
        let events = buffers.removeValue(forKey: target) ?? []
        let sequences = bufferHostSequences.removeValue(forKey: target) ?? []
        return events.enumerated().map { index, event in
            (event, index < sequences.count ? sequences[index] : nil)
        }
    }
    private func retireProjectionReads(hostID: String) {
        // Events held for a read that ends here never reach the transcript.
        for (target, events) in buffers where target.hostID == hostID && !events.isEmpty { breakChat(target) }
        historyGenerations = historyGenerations.filter { $0.key.hostID != hostID }
        buffers = buffers.filter { $0.key.hostID != hostID }
        bufferHostSequences = bufferHostSequences.filter { $0.key.hostID != hostID }
    }
    private func invalidateProjectionReads(hostID: String) {
        projectionOrder[hostID, default: .init()].invalidateReads()
        retireProjectionReads(hostID: hostID)
    }
    private func invalidateEvents(hostID: String) {
        retireRemoteReads(hostID: hostID)
        if let host = hosts[hostID], host.groupProjects != nil || host.groupProjectsError != nil {
            retiredGroupProjects[hostID] = (host.groupProjects, host.groupProjectsError)
        }
        hosts[hostID]?.groupProjects = nil
        hosts[hostID]?.groupProjectsError = nil
        clearFullReviews(hostID: hostID)
        invalidateProjectionReads(hostID: hostID)
        clearDispatcherVoiceCallActive(hostID: hostID)
        streamDiagnostics.disconnect(hostID: hostID)
        eventGenerations.removeValue(forKey: hostID)
        eventTasks.removeValue(forKey: hostID)?.cancel()
        eventDrainTasks.removeValue(forKey: hostID)?.cancel()
        overflowRecoveryTasks.removeValue(forKey: hostID)?.cancel()
        pendingEvents.removeValue(forKey: hostID)
        // Applied, but maybe ahead of queued events that are now dropped: those and this come again.
        unqueuedSequences.removeValue(forKey: hostID)
        snapshotWork.removeValue(forKey: hostID)
        pendingCatalogRebuilds.remove(hostID)
        catalogPatches.removeValue(forKey: hostID)
        completeSnapshotRevision.removeValue(forKey: hostID)
        restFallbackSnapshotRevision.removeValue(forKey: hostID)
        pendingConnectCapabilities.removeValue(forKey: hostID)
        signalSnapshotSettled(hostID: hostID)
        cancelRefresh(hostID: hostID)
        cancelHelperLabels(hostID: hostID)
        dispatcherSettingsTasks.removeValue(forKey: hostID)?.task.cancel()
    }

    private func cancelRefresh(hostID: String) {
        refreshTasks.removeValue(forKey: hostID)?.cancel()
        // A connection can drop without replacing its subscription. Retire caller-owned reads too,
        // and let the next permission event read immediately even if an old request hasn't returned.
        helperPermissionReads.removeValue(forKey: hostID)
        helperPermissionReadsQueued.removeValue(forKey: hostID)
        networkTasks.removeValue(forKey: hostID)?.task.cancel()
        refreshAgain.remove(hostID)
        catalogReadAsked.removeValue(forKey: hostID)
        fullRefreshRequested.remove(hostID)
        if catalogRefreshRequired.remove(hostID) != nil { owedCatalogs.insert(hostID) }
        // Tier 2 comes on the socket its Tier 1 came on, or not at all, so nothing waits for it past this one.
        if let pending = pendingTier2[hostID] {
            if !pending.rereadCatalog { owedCatalogs.insert(hostID) }
            forgetPendingTier2(hostID: hostID)
        }
        helperReadPasses.removeValue(forKey: hostID)
        if let projects = dirtyStatusProjects.removeValue(forKey: hostID) { owedStatusProjects[hostID, default: []].formUnion(projects) }
        resumedPasses.remove(hostID)
        staleCapabilities.remove(hostID)
        signalSnapshotSettled(hostID: hostID)
        trailingStatusRefresh.removeValue(forKey: hostID)?.cancel()
        lastCatalogPass.removeValue(forKey: hostID)
        cancelCatalogRetry(hostID: hostID)
    }

    // MARK: Failed catalog refresh (#1349)

    /// Rows this pairing can keep showing when a read fails: a complete catalog has loaded, and re-pairing
    /// (`clearAppearance`) has not dropped it since.
    private func hasCatalogToKeep(hostID: String) -> Bool {
        hosts[hostID]?.hasLoadedCatalog == true && lastCatalog[hostID] != nil
    }
    /// The desktop refused this pairing rather than failing to answer. The host shows that, whatever is loaded.
    nonisolated private static func refusesAccess(_ error: any Error) -> Bool {
        switch error as? AnnexTransportError {
        case .unauthorized, .forbidden, .identityMismatch, .trustRequired, .credentialMissing, .rejected(status: 401, code: _, message: _): true
        default: false
        }
    }
    /// A catalog read failed and nothing newer replaced it. The socket is live (losing it cancels the refresh), so a
    /// connected host with a loaded catalog keeps both, and commands stay available; otherwise the host shows the
    /// failure. The catalog is read again after a bounded delay, without waiting for a socket event, unless the desktop
    /// refused this pairing: repeating the read can't change that, so the next event or reconnect reads it instead.
    private func recordCatalogFailure(_ error: any Error, hostID: String) {
        guard let host = hosts[hostID] else { return }
        if !host.connection.canOperate || !hasCatalogToKeep(hostID: hostID) || Self.refusesAccess(error) {
            hosts[hostID]?.connection = .failed(Self.readableError(error))
        }
        hosts[hostID]?.catalogRefreshFailed = true
        if Self.refusesAccess(error) {
            cancelCatalogRetry(hostID: hostID)
            catalogRefreshRequired.insert(hostID)
            return
        }
        scheduleCatalogRetry(hostID: hostID)
    }
    private func scheduleCatalogRetry(hostID: String) {
        guard let generation = eventGenerations[hostID], !isSuspended else { return }
        // Whatever refreshes next, even a targeted refresh already queued, must be a full pass that reads the catalog
        // and doesn't count the snapshot from before the failure as current.
        fullRefreshRequested.insert(hostID)
        catalogRefreshRequired.insert(hostID)
        let attempt = catalogRetryAttempts[hostID, default: 0]
        catalogRetryAttempts[hostID] = attempt + 1
        catalogRetryTasks.removeValue(forKey: hostID)?.cancel()
        let delay = Self.catalogRetryDelays[min(attempt, Self.catalogRetryDelays.count - 1)]
        catalogRetryTasks[hostID] = catalogRetryClock.after(delay) { [weak self] in
            guard let self, self.eventGenerations[hostID] == generation else { return }
            self.catalogRetryTasks.removeValue(forKey: hostID)
            self.scheduleRefresh(hostID: hostID, requireCatalogRead: true)
        }
    }
    private func cancelCatalogRetry(hostID: String) {
        catalogRetryTasks.removeValue(forKey: hostID)?.cancel()
        catalogRetryAttempts.removeValue(forKey: hostID)
    }
    /// A complete socket snapshot is a successful catalog pass too.
    private func snapshotRepairedCatalog(hostID: String) {
        cancelCatalogRetry(hostID: hostID)
        guard hosts[hostID]?.catalogRefreshFailed == true else { return }
        if hosts[hostID]?.connection == .connected { hosts[hostID]?.catalogRefreshFailed = false }
        // Shown as failed since before any catalog loaded: a pass now finds this one and connects.
        else { scheduleRefresh(hostID: hostID) }
    }

    /// The safety refresh after a patched status event (see `statusRefreshInterval`): due one interval after the
    /// host's last catalog pass began, or at once when that was longer ago. Refreshes only the projects whose agents
    /// changed status when the catalog is already loaded (#1210); any full pass that begins first covers it.
    /// Structural events keep `scheduleRefresh`.
    private func scheduleStatusRefresh(hostID: String, projectIDs: Set<String>) {
        if projectIDs.isEmpty {
            fullRefreshRequested.insert(hostID)
            catalogRefreshRequired.insert(hostID)
        } else {
            dirtyStatusProjects[hostID, default: []].formUnion(projectIDs)
        }
        guard trailingStatusRefresh[hostID] == nil else { return }
        armStatusRefresh(hostID: hostID)
    }
    private func resumeStatusRefreshes() {
        guard statusRefreshesPaused else { return }
        statusRefreshesPaused = false
        for id in Array(trailingStatusRefresh.keys) { armStatusRefresh(hostID: id) }
    }
    private func armStatusRefresh(hostID: String) {
        trailingStatusRefresh.removeValue(forKey: hostID)?.cancel()
        guard !statusRefreshesPaused else {
            // Holds the place: a pass that covers it removes it like a timer, and the return arms what is left.
            trailingStatusRefresh[hostID] = Task {}
            return
        }
        let now = statusRefreshClock.now() // same clock as lastCatalogPass
        guard let last = lastCatalogPass[hostID], now < last + statusRefreshInterval else {
            triggerStatusRefresh(hostID: hostID)
            return
        }
        let detailedDelay = (last + statusRefreshInterval - now).components
        CompanionDetailedPerformance.refresh(.safety, .scheduled, delayMilliseconds: CompanionDetailedPerformance.finiteMilliseconds(Double(detailedDelay.seconds) + Double(detailedDelay.attoseconds) / 1e18))
        trailingStatusRefresh[hostID] = statusRefreshClock.timer.after(last + statusRefreshInterval - now) { [weak self] in
            self?.trailingStatusRefresh.removeValue(forKey: hostID)
            self?.triggerStatusRefresh(hostID: hostID)
        }
    }

    private func triggerStatusRefresh(hostID: String) {
        CompanionDetailedPerformance.refresh(.safety, .started)
        let canTarget = !fullRefreshRequested.contains(hostID)
            && !(dirtyStatusProjects[hostID]?.isEmpty ?? true)
            && lastCatalog[hostID]?["projects"] != nil
            && hosts[hostID]?.connection == .connected
            && hosts[hostID]?.catalogRefreshFailed != true // a failed refresh still owes a full pass (#1349)
        scheduleRefresh(hostID: hostID, full: !canTarget, requireCatalogRead: !canTarget)
    }

    private func subscribe(to transport: any AnnexTransporting, hostID: String) async -> UUID? {
        invalidateEvents(hostID: hostID)
        awaitsBaseline.insert(hostID)
        let generation = UUID()
        eventGenerations[hostID] = generation
        let stream = await transport.events()
        guard eventGenerations[hostID] == generation else { return nil }
        eventTasks[hostID] = Task { [weak self] in
            do {
                var sawFirstEvent = false
                for try await event in stream {
                    guard !Task.isCancelled, self?.eventGenerations[hostID] == generation else { return }
                    // `AnnexTransport.events()` replays its pre-connect `.disconnected` state before
                    // `register`/`reconnect` calls `connect()`. Ignore only that leading replay so startup and
                    // reconnect do not transiently broadcast `.offline` and a spurious `.resyncRequired` (#1179).
                    if !sawFirstEvent {
                        sawFirstEvent = true
                        if case .connection(.disconnected) = event { continue }
                    }
                    self?.enqueue(event, hostID: hostID, generation: generation)
                }
                await self?.eventDrainTasks[hostID]?.value
                guard !Task.isCancelled, self?.eventGenerations[hostID] == generation else { return }
                self?.subscriptionEnded(hostID: hostID, error: AnnexTransportError.disconnected)
            } catch {
                guard !Task.isCancelled, self?.eventGenerations[hostID] == generation else { return }
                self?.subscriptionEnded(hostID: hostID, error: error)
            }
        }
        return generation
    }

    private static func canCoalesceSnapshots(_ previous: AnnexEnvelope, _ latest: AnnexEnvelope) -> Bool {
        guard previous.epoch == latest.epoch, previous.controlEpoch == latest.controlEpoch,
              previous.iconReferencesEnabled == latest.iconReferencesEnabled,
              case .object(let older)? = previous.payload, case .object(let newer)? = latest.payload,
              older["snapshotTruncated"] == nil, newer["snapshotTruncated"] == nil,
              Set(older.keys) == Set(newer.keys) else { return false }
        func hasMap(_ value: AnnexJSON?) -> Bool {
            if case .object(_)? = value { return true }
            return false
        }
        return ["agentIcons", "projectIcons"].allSatisfy { hasMap(older[$0]) == hasMap(newer[$0]) }
            && ["agents", "projects"].allSatisfy {
                hasMap(older["iconRefs"]?[$0]) == hasMap(newer["iconRefs"]?[$0])
            }
    }

    private func enqueue(_ event: AnnexTransportEvent, hostID: String, generation: UUID) {
        guard overflowRecoveryTasks[hostID] == nil else { return }
        switch event {
        case .connection(.disconnected), .connection(.suspended), .resyncRequired:
            resolvedGrantRequests[hostID] = nil
        default: break
        }
        if case .resyncRequired(.serverRestart) = event {
            projectionOrder[hostID, default: .init()].resetForServerRestart()
            retireProjectionReads(hostID: hostID)
            dismissedArtifactPresentations[hostID] = nil
        }
        if case .message(let envelope) = event {
            if envelope.isBaseline {
                let token = projectionOrder[hostID]?.token
                guard projectionOrder[hostID, default: .init()].admitSnapshot(envelope) else { return }
                // The desktop counts it as delivered. Until it's applied, there's nowhere to continue from.
                appliedPoints.removeValue(forKey: hostID)
                if envelope.payload != nil {
                    // A freshly admitted WebSocket snapshot with a payload supersedes an earlier REST catalog request;
                    // if it turns out to be incomplete, receive("snapshot") schedules a full REST fallback (#1210).
                    catalogRefreshRequired.remove(hostID)
                } else {
                    // A payload-less snapshot cannot populate the catalog; force a REST fallback (#1210).
                    completeSnapshotRevision.removeValue(forKey: hostID)
                    readCatalogAfterSnapshot(hostID: hostID)
                }
                if token != projectionOrder[hostID]?.token {
                    clearFullReviews(hostID: hostID)
                    retireProjectionReads(hostID: hostID)
                    beginSynchronizing(hostID: hostID)
                    needsCatchUp.insert(hostID)
                    emit(.resyncRequired(hostID: hostID)); emitHosts()
                    scheduleRefresh(hostID: hostID)
                }
            } else if !projectionOrder[hostID, default: .init()].admitEvent(envelope) { return }
        }
        var event = event
        if case .resumed(let resumption) = event {
            // One event for however much was missed, so a long absence can't overflow this queue. What each needs in
            // wire order happens here, as for one that arrives alone.
            if !resumption.socketSurvived { projectionOrder[hostID, default: .init()].rewindEvents(to: resumption.sinceSequence) }
            let events = resumption.events.filter { projectionOrder[hostID, default: .init()].admitEvent($0) }
            for envelope in events { applyHeader(envelope, hostID: hostID) }
            event = .resumed(.init(epoch: resumption.epoch, sinceSequence: resumption.sinceSequence, lastSequence: resumption.lastSequence,
                                   capabilitiesMatched: resumption.capabilitiesMatched, socketSurvived: resumption.socketSurvived,
                                   events: events, deliveredSequence: resumption.deliveredSequence, skippedEvents: resumption.skippedEvents))
        }
        if case .message(let envelope) = event, let payload = envelope.payload {
            switch envelope.type {
            case "app_update:changed":
                // Progress can flood, so it never waits in the queue or fills it.
                applyHeader(envelope, hostID: hostID)
                if let sequence = envelope.seq { unqueuedSequences[hostID] = sequence }
                if eventDrainTasks[hostID] == nil { noteUnqueued(hostID: hostID) }
                return
            case "snapshot", AnnexEnvelope.tier1Type:
                // These independent headers stay in wire order, ahead of slow icon/catalog work.
                let epoch = envelope.controlEpoch ?? envelope.epoch
                let resolved = resolvedGrantRequests[hostID] ?? []
                let requests = payload["grantRequests"] ?? .array([])
                hosts[hostID]?.grantRequests = Self.grantRequests(from: requests, hostID: hostID, epoch: epoch).filter { !resolved.contains($0.id) }
                let dismissed = dismissedArtifactPresentationIDs(hostID: hostID, epoch: epoch)
                hosts[hostID]?.artifactPresentations = AnnexAgentArtifact.Presentation.list(payload[AnnexAgentArtifact.Presentation.snapshotField])
                    .filter { !dismissed.contains($0.presentationId) }.map { .init(hostID: hostID, entry: $0) }
                snapshotEpochs[hostID] = epoch
                applyAppUpdate(payload["appUpdate"], hostID: hostID)
                emitHosts()
                if case .message(let previous)? = pendingEvents[hostID]?.last, previous.type == "snapshot", envelope.type == "snapshot",
                   Self.canCoalesceSnapshots(previous, envelope) {
                    pendingEvents[hostID]?.removeLast()
                }
            default: applyHeader(envelope, hostID: hostID)
            }
        }
        // Transport emits connected before every snapshot, not just on a new socket.
        if case .connection(.connected) = event,
           case .message(let previous)? = pendingEvents[hostID]?.last, previous.isBaseline { return }
        guard (pendingEvents[hostID]?.count ?? 0) < 256 else {
            subscriptionEnded(hostID: hostID, error: AnnexTransportError.queueOverflow)
            return
        }
        pendingEvents[hostID, default: []].append(event)
        guard eventDrainTasks[hostID] == nil else { return }
        eventDrainTasks[hostID] = Task { [weak self] in
            while !Task.isCancelled, self?.eventGenerations[hostID] == generation,
                  let event = self?.pendingEvents[hostID]?.first {
                self?.pendingEvents[hostID]?.removeFirst()
                await self?.receive(event, hostID: hostID)
                if case .message(let envelope) = event { self?.noteApplied(envelope, hostID: hostID, generation: generation) }
            }
            guard self?.eventGenerations[hostID] == generation else { return }
            self?.noteUnqueued(hostID: hostID)
            self?.eventDrainTasks[hostID] = nil
        }
    }

    /// Events whose effect mustn't wait behind slow icon or catalog work.
    private func applyHeader(_ envelope: AnnexEnvelope, hostID: String) {
        guard let payload = envelope.payload else { return }
        switch envelope.type {
        case "app_update:changed":
            applyAppUpdate(payload, hostID: hostID, isEvent: true)
            emitHosts()
        case "grant_request:opened":
            if let id = payload["requestId"]?.string { resolvedGrantRequests[hostID]?.remove(id) }
        case "grant_request:resolved":
            dropGrantRequests(payload["requestIds"].arrayValue.compactMap(\.string), hostID: hostID)
        case AnnexAgentArtifact.Presentation.event:
            guard let change = AnnexAgentArtifact.PresentationChange.decode(payload) else { return }
            // A closed or dismissed id stays gone, even if its `presented` or an older snapshot arrives later.
            if change.action != .presented { _ = tombstoneArtifactPresentation(change.presentationId, hostID: hostID) }
            guard change.action != .presented
                    || !dismissedArtifactPresentationIDs(hostID: hostID, epoch: envelope.controlEpoch ?? envelope.epoch).contains(change.presentationId),
                  let current = hosts[hostID]?.artifactPresentations else { return }
            let next = change.applied(to: current.map(\.entry)).map { CompanionArtifactPresentation(hostID: hostID, entry: $0) }
            guard next != current else { return }
            hosts[hostID]?.artifactPresentations = next
            emitHosts()
        default: break
        }
    }

    // MARK: Continuing a connection (`wsResume`, `backgroundLease`)

    private func noteApplied(_ envelope: AnnexEnvelope, hostID: String, generation: UUID) {
        guard eventGenerations[hostID] == generation, let sequence = envelope.seq else { return }
        advanceApplied(to: sequence, hostID: hostID)
    }
    /// Only when nothing that came earlier is still queued.
    private func noteUnqueued(hostID: String) {
        if let sequence = unqueuedSequences.removeValue(forKey: hostID) { advanceApplied(to: sequence, hostID: hostID) }
    }
    private func advanceApplied(to sequence: Int64, hostID: String) {
        if let point = pendingTier2[hostID]?.point, sequence > point.sequence { pendingTier2[hostID]?.point = .init(epoch: point.epoch, sequence: sequence) }
        guard let point = appliedPoints[hostID], sequence > point.sequence else { return }
        appliedPoints[hostID] = .init(epoch: point.epoch, sequence: sequence)
    }
    /// Another pairing, or no pairing: nothing from this one may be continued.
    private func forgetResumption(hostID: String) {
        appliedPoints.removeValue(forKey: hostID)
        owedCatalogs.remove(hostID)
        owedStatusProjects.removeValue(forKey: hostID)
        retiredGroupProjects.removeValue(forKey: hostID)
    }
    /// A complete catalog was applied, so nothing from before it is owed.
    private func settleOwedCatalog(hostID: String) {
        owedCatalogs.remove(hostID)
        owedStatusProjects.removeValue(forKey: hostID)
    }

    /// Continues with the state this host already shows, plus what it missed.
    private func receive(_ resumption: AnnexResumption, hostID: String) async {
        guard let generation = eventGenerations[hostID] else { return }
        if !resumption.socketSurvived {
            // Everything sent before this has been applied, except what arrived while this waited.
            if let sequence = unqueuedSequences[hostID], sequence <= resumption.sinceSequence { noteUnqueued(hostID: hostID) }
            // The desktop continued from what was sent. Anything sent but not applied here would be lost for good.
            guard let point = appliedPoints[hostID], point.epoch == resumption.epoch,
                  point.sequence >= resumption.deliveredSequence, point.sequence <= resumption.sinceSequence,
                  hasCatalogToKeep(hostID: hostID) else {
                appliedPoints.removeValue(forKey: hostID)
                recoverOverflow(hostID: hostID)
                return
            }
            awaitsBaseline.remove(hostID)
            stopWatchingForStall(hostID: hostID)
            reconnects[hostID]?.isProbing = false
            if let retired = retiredGroupProjects.removeValue(forKey: hostID), hosts[hostID]?.groupProjects == nil {
                hosts[hostID]?.groupProjects = retired.groups
                hosts[hostID]?.groupProjectsError = retired.error
            }
            if resumption.skippedEvents { rereadChats(hostID: hostID) }
            let owesCatalog = owedCatalogs.contains(hostID) || hosts[hostID]?.catalogRefreshFailed == true
            if !owesCatalog, let revision = projectionOrder[hostID]?.snapshotRevision { completeSnapshotRevision[hostID] = revision }
            // A status shown by its event may not have reached the rows yet.
            if let catalog = lastCatalog[hostID] { applyCatalog(catalog, hostID: hostID) }
            lastCatalogPass[hostID] = statusRefreshClock.now()
            if let projects = owedStatusProjects.removeValue(forKey: hostID) { scheduleStatusRefresh(hostID: hostID, projectIDs: projects) }
            beginSynchronizing(hostID: hostID)
            resumedPasses.insert(hostID)
            if !resumption.capabilitiesMatched { staleCapabilities.insert(hostID) }
            scheduleRefresh(hostID: hostID, requireCatalogRead: owesCatalog)
            emitHosts()
        } else if resumption.skippedEvents {
            rereadChats(hostID: hostID)
            beginSynchronizing(hostID: hostID)
            resumedPasses.insert(hostID)
            scheduleRefresh(hostID: hostID)
            emitHosts()
        }
        for envelope in resumption.events {
            await receive(.message(envelope), hostID: hostID)
            guard !Task.isCancelled, eventGenerations[hostID] == generation else { return }
            noteApplied(envelope, hostID: hostID, generation: generation)
        }
        if appliedPoints[hostID]?.epoch == resumption.epoch { advanceApplied(to: resumption.lastSequence, hostID: hostID) }
    }

    // MARK: Continuing a chat (`chatDelta`)

    /// The transcript a chat can catch up from, if the desktop run and session that numbered its events still stand.
    private func chatStart(for target: CompanionTarget, epoch: String) -> (base: CompanionChatBase, transcript: CompanionChatProjector)? {
        guard let base = chatBases[target], base.epoch == epoch,
              let transcript = base.beforeBreak ?? projections[target], transcript.sessionID == base.sessionID else { return nil }
        return (base, transcript)
    }
    /// Events of this chat were missed, so whatever follows isn't continuous with what it shows now.
    private func breakChat(_ target: CompanionTarget) {
        chatBreaks[target.hostID] = UUID()
        projections[target]?.controls.awaitingStartModel = false
        guard chatBases[target] != nil, chatBases[target]?.beforeBreak == nil else { return }
        chatBases[target]?.beforeBreak = projections[target]
    }
    private func breakChats(hostID: String) {
        chatBreaks[hostID] = UUID()
        for target in Array(projections.keys) where target.hostID == hostID { breakChat(target) }
    }

    /// A replay with skips doesn't say whose events are missing, so no chat can continue: each is read whole again, open
    /// ones as soon as the host is back.
    private func rereadChats(hostID: String) {
        breakChats(hostID: hostID)
        chatBases = chatBases.filter { $0.key.hostID != hostID }
        clearFullReviews(hostID: hostID)
        emit(.resyncRequired(hostID: hostID))
    }

    private func subscriptionEnded(hostID: String, error: Error) {
        if error as? AnnexTransportError == .queueOverflow {
            recoverOverflow(hostID: hostID)
            return
        }
        invalidateEvents(hostID: hostID)
        clearDispatcherVoiceCallActive(hostID: hostID)
        endReconnectPresentation(hostID: hostID)
        setUnavailable(.failed(Self.readableError(error)), hostID: hostID)
        emit(.resyncRequired(hostID: hostID))
        emitHosts()
    }

    /// An incomplete bounded stream needs a fresh snapshot and history, not a permanent failed subscription.
    private func recoverOverflow(hostID: String) {
        guard !isSuspended, let generation = eventGenerations[hostID],
              transports[hostID] != nil, overflowRecoveryTasks[hostID] == nil else { return }
        let drain = eventDrainTasks[hostID]
        let refresh = refreshTasks[hostID]
        let network = networkTasks[hostID]?.task
        eventTasks[hostID]?.cancel()
        pendingEvents.removeValue(forKey: hostID)
        // Progress headers can be ahead of the dropped queue. Neither those nor the interrupted drain
        // establish a safe checkpoint. Recovery must open with a snapshot.
        appliedPoints.removeValue(forKey: hostID)
        unqueuedSequences.removeValue(forKey: hostID)
        cancelRefresh(hostID: hostID)
        clearFullReviews(hostID: hostID)
        invalidateProjectionReads(hostID: hostID)
        clearDispatcherVoiceCallActive(hostID: hostID)
        streamDiagnostics.disconnect(hostID: hostID)
        beginSynchronizing(hostID: hostID)
        needsCatchUp.insert(hostID)
        emitHosts()
        emit(.resyncRequired(hostID: hostID))
        overflowRecoveryTasks[hostID] = Task { [weak self] in
            // Preserve ordering of in-flight membership/refusal callbacks before the new connection's reads.
            await drain?.value
            await refresh?.value
            await network?.value
            guard !Task.isCancelled, self?.eventGenerations[hostID] == generation else { return }
            self?.overflowRecoveryTasks.removeValue(forKey: hostID)
            await self?.reopenConnection(hostID: hostID)
        }
    }

    // Catalog reads must not stall consumption of the bounded transport stream.
    // Coalesce bursts into one active read plus at most one follow-up refresh.
    private func scheduleRefresh(hostID: String, full: Bool = true, requireCatalogRead: Bool = false) {
        CompanionDetailedPerformance.refresh(full ? .fullCatalog : .dirtyProject, .scheduled)
        if full { fullRefreshRequested.insert(hostID) }
        if requireCatalogRead { catalogRefreshRequired.insert(hostID) }
        guard let generation = eventGenerations[hostID], !isSuspended else { return }
        guard refreshTasks[hostID] == nil else { refreshAgain.insert(hostID); return }
        refreshTasks[hostID] = Task { [weak self] in
            repeat {
                self?.refreshAgain.remove(hostID)
                guard !Task.isCancelled, self?.eventGenerations[hostID] == generation else { return }
                let runFull = self?.fullRefreshRequested.remove(hostID) != nil
                if runFull {
                    await self?.refresh(hostID: hostID)
                } else {
                    if let self { self.lastCatalogPass[hostID] = self.statusRefreshClock.now() }
                    self?.trailingStatusRefresh.removeValue(forKey: hostID)?.cancel()
                    let projectIDs = Array(self?.dirtyStatusProjects.removeValue(forKey: hostID) ?? []).sorted()
                    if !projectIDs.isEmpty {
                        await self?.refreshDirtyProjects(hostID: hostID, projectIDs: projectIDs)
                    }
                }
                guard !Task.isCancelled, self?.eventGenerations[hostID] == generation else { return }
            } while self?.refreshAgain.contains(hostID) == true
            self?.refreshTasks.removeValue(forKey: hostID)
        }
    }

    /// The snapshot didn't bring a whole catalog. A pass that hasn't yet decided whether to read one can still do it,
    /// so only a later one needs another pass (#1253).
    private func readCatalogAfterSnapshot(hostID: String) {
        guard catalogReadAsked[hostID] != nil else { return scheduleRefresh(hostID: hostID, requireCatalogRead: true) }
        catalogReadAsked[hostID] = true
        catalogRefreshRequired.insert(hostID)
    }

    /// Nothing is read or sent for control before this connection's capabilities say this device may.
    private func requireControl(_ hostID: String) throws -> AnnexCapabilities {
        guard let capabilities = capabilities[hostID] else { throw CompanionServiceError.noControl }
        return capabilities
    }
    private func execute(_ kind: AnnexCommand.Kind, id: String, hostID: String, validateReceipt: Bool = true, expectedEpoch: String? = nil) async throws -> AnnexCommandReceipt {
        let caps = try requireControl(hostID)
        let key = CompanionCommandKey(hostID: hostID, commandID: id)
        guard !expiredCommandIDs.contains(key) else {
            throw CompanionServiceError.uncertain("The computer restarted. Refresh the conversation to check the previous command.")
        }
        if let expectedEpoch, expectedEpoch != caps.epoch {
            throw CompanionServiceError.rejected("The original computer epoch changed. Read its settings before editing again.")
        }
        let command = savedCommands[key] ?? AnnexCommand(commandID: id, epoch: expectedEpoch ?? caps.epoch, kind: kind)
        guard command.epoch == caps.epoch else { throw CompanionServiceError.uncertain("The computer restarted. Refresh the conversation to check the previous command.") }
        savedCommands[key] = command
        do {
            let receipt = try await transport(for: hostID).execute(command)
            if let error = wrongMachineError(receipt, command: command, hostID: hostID) { throw error }
            if validateReceipt, let error = Self.receiptError(receipt, attachmentCount: command.attachmentCount) { throw error }
            return receipt
        } catch let error as CompanionServiceError { throw error }
        catch let error as CompanionAttachmentError { throw error }
        catch AnnexTransportError.rejected(_, "incomplete_representation", let message) {
            throw CompanionServiceError.incompleteRepresentation(message ?? "Fetch and review this request again before allowing it.")
        }
        catch AnnexTransportError.rejected(_, "voice_call_active", let message) {
            throw CompanionServiceError.voiceCallActive(Self.voiceCallActiveMessage(message))
        }
        catch AnnexTransportError.commandOutcomeUnknown { throw CompanionServiceError.uncertain("The computer may have received this command, but its reply was lost.") }
        catch { throw CompanionServiceError.rejected(Self.readableError(error)) }
    }
    /// A `wrong_machine` refusal: the agent is on another machine. It's never sent on there by itself: the command
    /// carries this desktop's epoch and session, so only the person can decide to do it again on the other one.
    private func wrongMachineError(_ receipt: AnnexCommandReceipt, command: AnnexCommand, hostID: String) -> CompanionServiceError? {
        guard let machine = receipt.wrongMachine, machine != hostID.lowercased() else { return nil }
        let other = hosts[machine]
        let agentID = command.agentReference.map { AnnexAgentAddress(parsing: $0).agentID }
        let agent = agentID.flatMap { id in other?.allAgents.first { $0.id.agentID == id } }
        return .wrongMachine(.init(machine: machine, machineName: other?.name, agentName: agent?.name, target: agent?.id))
    }

    /// What a receipt means for the user: nil when the command was dispatched. Image refusals keep their own recovery.
    nonisolated static func receiptError(_ receipt: AnnexCommandReceipt, attachmentCount: Int = 0) -> Error? {
        switch receipt.status {
        case .completed: return nil
        case .rejected:
            switch receipt.error?.code {
            case "incomplete_representation": return CompanionServiceError.incompleteRepresentation(rejectionMessage(receipt.error))
            case "voice_call_active": return CompanionServiceError.voiceCallActive(rejectionMessage(receipt.error))
            case "attachment_unavailable": return CompanionAttachmentError.attachmentUnavailable
            case "images_not_supported": return CompanionAttachmentError.imagesNotSupported
            case "not_chat" where attachmentCount > 0: return CompanionServiceError.rejected(notChatMessage)
            default: return CompanionServiceError.rejected(rejectionMessage(receipt.error))
            }
        case .failed: return CompanionServiceError.uncertain(failureMessage(receipt.error))
        }
    }
    /// Refusals branch on the code. The desktop's message is a sentence only for some codes; otherwise it is the code itself.
    nonisolated static func voiceCallActiveMessage(_ message: String?) -> String {
        CompanionAgentCommandError.message(code: "voice_call_active", message: message) ?? CompanionDispatcher.voiceCallActiveRefusal
    }
    nonisolated static func rejectionMessage(_ failure: AnnexCommandReceipt.Failure?) -> String {
        guard let failure else { return "The computer rejected this command." }
        if failure.code == "too_large" { return "The computer rejected this command because it is too large." }
        return CompanionAgentCommandError.message(code: failure.code, message: failure.message)
            ?? (failure.message.isEmpty || failure.message == failure.code ? "The computer rejected this command (\(failure.code))." : failure.message)
    }
    /// A failed command may have had partial effects; the desktop's sentence says what happened when it sends one.
    nonisolated static func failureMessage(_ failure: AnnexCommandReceipt.Failure?) -> String {
        let fallback = "The command may have partially run. Refresh to check its result."
        guard let failure else { return fallback }
        if !failure.message.isEmpty, failure.message != failure.code { return failure.message }
        return CompanionAgentCommandError.message(code: failure.code, message: nil) ?? fallback
    }
    private func session(for target: CompanionTarget) throws -> String {
        guard let session = projections[target]?.sessionID else { throw CompanionServiceError.unavailable("Refresh the conversation before sending a command.") }
        return session
    }
    func agentArtifactScope(for target: CompanionTarget) -> CompanionAgentArtifactScope? {
        guard !isSuspended, let caps = capabilities[target.hostID], caps.supportsAgentArtifacts,
              let id = registeredTransportIDs[target.hostID], transportLeases[target.hostID]?.isLive == true else { return nil }
        return .init(target: target, transportID: id, epoch: caps.epoch)
    }

    func agentArtifact(_ request: AnnexAgentArtifact.Request, scope: CompanionAgentArtifactScope) async throws -> AnnexAgentArtifact.Reply {
        guard agentArtifactScope(for: scope.target) == scope else { throw AnnexTransportError.disconnected }
        let reply = try await transport(for: scope.target.hostID).agentArtifact(request)
        guard agentArtifactScope(for: scope.target) == scope else { throw AnnexTransportError.disconnected }
        return reply
    }

    /// The names behind this computer's agent ids, from its catalog.
    private func artifactPeople(on hostID: String) -> CompanionArtifactPeople {
        guard let host = hosts[hostID] else { return .init() }
        var people = CompanionArtifactPeople()
        for agent in host.allAgents where !agent.isQuick {
            people.agents[agent.id.agentID] = .init(agentID: agent.id.agentID, projectID: agent.id.projectID,
                                                    name: agent.name, wakeIfSleeping: false)
        }
        if let id = host.dispatcher?.agent?.id.agentID { people.dispatcherIDs = [id] }
        return people
    }

    private func transport(for hostID: String) throws -> any AnnexTransporting {
        guard let transport = transports[hostID] else { throw CompanionServiceError.unavailable("This computer is not paired.") }
        return transport
    }
    private var sortedHosts: [CompanionHost] { hosts.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
    private func emit(_ event: CompanionEvent) { for continuation in subscribers.values { continuation.yield(event) } }
    private func emitHosts() { emit(.hosts(sortedHosts)) }

    private func receive(_ event: AnnexTransportEvent, hostID: String) async {
        switch event {
        case .connection(let state):
            CompanionDetailedPerformance.connection(state)
            if state == .connecting { CompanionVoiceWire.connectionChanged(hostID: hostID) }
            let wasConnecting = hosts[hostID]?.connection == .connecting || reconnects[hostID]?.isProbing == true
            let staysOffline = hosts[hostID]?.connection == .offline && reconnects[hostID]?.isSettled == true
            reconnects[hostID]?.isProbing = false
            switch state {
            // It answered, or `onUnreachable` takes over (a too-large response is a reachable computer).
            case .connected, .reconnecting, .failed, .retrying: stopWatchingForStall(hostID: hostID)
            case .connecting, .disconnected, .suspended: break
            }
            if state != .connected {
                streamDiagnostics.disconnect(hostID: hostID)
                clearFullReviews(hostID: hostID)
                clearDispatcherVoiceCallActive(hostID: hostID)
                // The subscription's initial disconnected report may drain after
                // connect has begun. It does not retire a read of this first session.
                if state != .connecting, !wasConnecting {
                    invalidateProjectionReads(hostID: hostID)
                }
            }
            switch state {
            case .connected:
                // Every socket snapshot emits connected, including broadcasts on the same socket.
                // A reconnect's preceding resync may already be reading (or have read) the catalog.
                // Neither needs another full pass; catalog-change events still enqueue follow-ups.
                // Exception: a connected host with a failed catalog refresh (for example after a manual reconnect
                // whose invalidateEvents cancelled the retry timer without leaving .connected) still needs a pass (#1349).
                // So does one whose Tier 2 was lost: if the next snapshot is refused, nothing else would complete it.
                let staleConnected = hosts[hostID]?.connection == .connected
                    && (hosts[hostID]?.catalogRefreshFailed == true
                        || hosts[hostID]?.freshensQuietly == true && owedCatalogs.contains(hostID))
                if (hosts[hostID]?.connection == .connected && (!staleConnected || refreshTasks[hostID] != nil)) ||
                    (hosts[hostID]?.connection == .synchronizing && refreshTasks[hostID] != nil) { break }
                if !staleConnected { beginSynchronizing(hostID: hostID); emitHosts() }
                needsCatchUp.insert(hostID)
                scheduleRefresh(hostID: hostID)
            case .connecting:
                cancelRefresh(hostID: hostID)
                beginReconnectPresentation(hostID: hostID)
                if reconnects[hostID]?.isSettled == true {
                    reconnects[hostID]?.isProbing = true
                    setUnavailable(.offline, hostID: hostID)
                } else { setUnavailable(.connecting, hostID: hostID) }
            case .disconnected, .suspended:
                cancelRefresh(hostID: hostID)
                pauseReconnectPresentation(hostID: hostID)
                setUnavailable(.offline, hostID: hostID)
                emit(.resyncRequired(hostID: hostID))
            case .reconnecting:
                cancelRefresh(hostID: hostID)
                beginReconnectPresentation(hostID: hostID)
                reconnects[hostID]?.failures += 1
                if reconnects[hostID]?.isSettled == true {
                    // A silent attempt failed, or a connection it opened dropped before it was ready.
                    let wasOffline = hosts[hostID]?.connection == .offline
                    setUnavailable(.offline, hostID: hostID)
                    if !wasOffline { emit(.resyncRequired(hostID: hostID)) }
                } else {
                    setUnavailable(.reconnecting, hostID: hostID)
                    if reconnects[hostID]?.failures ?? 0 >= Self.settledOfflineAttemptThreshold { settleOffline(hostID: hostID) }
                }
            case .failed(let error):
                if case .rejected(status: 401, code: "peer_not_paired", message: _) = error {
                    let generation = eventGenerations[hostID]
                    await onNetworkRefusal?(hostID)
                    guard !Task.isCancelled, eventGenerations[hostID] == generation, hosts[hostID] != nil else { return }
                }
                cancelRefresh(hostID: hostID)
                endReconnectPresentation(hostID: hostID)
                setUnavailable(.failed(Self.readableError(error)), hostID: hostID)
            case .retrying(_, _, let error):
                cancelRefresh(hostID: hostID)
                endReconnectPresentation(hostID: hostID)
                setUnavailable(error == .desktopTooOld ? .desktopTooOld : .failed(Self.readableError(error) + " We'll try again shortly."), hostID: hostID)
            }
            // A silent attempt that changes nothing on screen reports nothing.
            if !staysOffline || hosts[hostID]?.connection != .offline { emitHosts() }
            switch state {
            case .reconnecting, .failed: if !isSuspended { onUnreachable?(hostID) }
            default: break
            }
        case .resumed(let resumption):
            await receive(resumption, hostID: hostID)
        case .resyncRequired(let reason):
            awaitsBaseline.insert(hostID)
            forgetPendingTier2(hostID: hostID)
            retireRemoteReads(hostID: hostID)
            clearFullReviews(hostID: hostID)
            clearDispatcherVoiceCallActive(hostID: hostID)
            if reason == .serverRestart { projectionOrder[hostID]?.resetChats() }
            invalidateProjectionReads(hostID: hostID)
            // The next snapshot is whole; events missed since may have reopened a request.
            beginSynchronizing(hostID: hostID)
            emit(.resyncRequired(hostID: hostID)); emitHosts()
            needsCatchUp.insert(hostID)
            scheduleRefresh(hostID: hostID, requireCatalogRead: !hasPendingSnapshot(hostID: hostID))
            // Store keeps active conversations blocked until its history is refreshed.
        case .message(let envelope):
            // The first frame of a connection that didn't resume.
            if awaitsBaseline.remove(hostID) != nil { breakChats(hostID: hostID) }
            let detailedUpdate = CompanionDetailedPerformance.beginUpdate(envelope,
                target: envelope.payload?["agentId"]?.string.flatMap { self.target(agentID: $0, hostID: hostID) })
            defer { CompanionDetailedPerformance.endUpdate(detailedUpdate) }
            guard projectionOrder[hostID]?.matches(envelope) != false else {
                if envelope.isBaseline { signalSnapshotSettled(hostID: hostID) }
                return
            }
            guard let payload = envelope.payload else {
                if envelope.isBaseline {
                    completeSnapshotRevision.removeValue(forKey: hostID)
                    readCatalogAfterSnapshot(hostID: hostID)
                    signalSnapshotSettled(hostID: hostID)
                }
                return
            }
            switch envelope.type {
            case "network:changed":
                if let snapshot = try? payload.decode(AnnexNetworkSnapshot.self) {
                    await onNetwork?(hostID, snapshot)
                }
            case "network:updated":
                if let snapshot = try? payload["summary"]?.decode(AnnexNetworkSnapshot.self) { await onNetwork?(hostID, snapshot) }
            case "agent:updated", "project:updated":
                applyEntityPatch(payload, type: envelope.type, hostID: hostID)
            case AnnexEnvelope.tier2Type:
                await applyTier2(envelope, payload: payload, hostID: hostID)
            case "snapshot", AnnexEnvelope.tier1Type:
                // Tier 1 is the same snapshot with only the agents that aren't asleep, and without what Tier 2 brings.
                let isTier1 = envelope.type == AnnexEnvelope.tier1Type
                forgetPendingTier2(hostID: hostID)
                let performanceSnapshotStart = CompanionPerformance.begin(), performanceSnapshotFence = AnnexDiagnosticsCaptureFence.capture()
                let work = UUID()
                snapshotWork[hostID] = work
                defer {
                    if snapshotWork[hostID] == work { snapshotWork.removeValue(forKey: hostID) }
                    signalSnapshotSettled(hostID: hostID)
                }
                if !isTier1 {
                    applyGroupProjects(payload["groupProjects"], hostID: hostID)
                    applyProjectLinks(payload, hostID: hostID)
                }
                applyDispatcherPresence(payload["dispatcherPresence"], hostID: hostID)
                if let quick = payload["quickAgents"] { quickCatalog[hostID] = quick }
                let dispatcherBefore = dispatcherCatalog[hostID]
                if let dispatcher = payload["dispatcher"] { rememberDispatcher(dispatcher, hostID: hostID) }
                // A change to its name, look, CLI or model, or its chat waking or sleeping, changes its settings and confirmations.
                let dispatcherChanged = dispatcherCatalog[hostID] != dispatcherBefore
                if !isTier1 { applyPtyHost(payload["ptyHost"], hostID: hostID) }
                let generation = eventGenerations[hostID]
                let token = projectionOrder[hostID]?.token
                let performanceFirstSegment = CompanionPerformance.synchronousActivity(.snapshotApply, since: performanceSnapshotStart)
                let icons = await (iconCatalog[hostID] ?? .init()).applyingSnapshot(envelope, host: hostID, store: iconStore)
                guard eventGenerations[hostID] == generation, projectionOrder[hostID]?.token == token, hosts[hostID] != nil else { return }
                let performanceSnapshotResume = CompanionPerformance.begin()
                iconCatalog[hostID] = icons
                if !isTier1 { hosts[hostID]?.snapshotTruncationNotice = CompanionIconCatalog.omissionNotice(envelope) }
                let currentRevision = projectionOrder[hostID]?.snapshotRevision
                let alreadyCoveredByRest = currentRevision != nil
                    && restFallbackSnapshotRevision[hostID] == currentRevision
                    && hosts[hostID]?.hasLoadedCatalog == true
                if isTier1, let currentRevision { awaitTier2(of: envelope, payload: payload, revision: currentRevision, hostID: hostID) }
                if alreadyCoveredByRest {
                    pendingTier2[hostID]?.rereadCatalog = true
                    // A REST fallback already applied a fresher catalog for this `snapshotRevision` after
                    // the pending-snapshot bound expired; keep those project/agent rows intact while
                    // refreshing icons and snapshot-only metadata (#1210).
                    if let existingCatalog = lastCatalog[hostID] {
                        applyCatalog(existingCatalog, hostID: hostID)
                    }
                    catalogRefreshRequired.remove(hostID)
                } else if isTier1 {
                    catalogPatches.removeValue(forKey: hostID)
                    completeSnapshotRevision.removeValue(forKey: hostID)
                    if !hasCatalogToKeep(hostID: hostID) {
                        partialCatalogs.insert(hostID)
                        hosts[hostID]?.hasLoadedCatalog = false
                    }
                    applyCatalog(CompanionProgressiveSnapshot.catalog(tier1: payload, over: lastCatalog[hostID]), hostID: hostID)
                    dirtyStatusProjects.removeValue(forKey: hostID)
                    lastCatalogPass[hostID] = statusRefreshClock.now()
                    trailingStatusRefresh.removeValue(forKey: hostID)?.cancel()
                } else {
                    catalogPatches.removeValue(forKey: hostID)
                    partialCatalogs.remove(hostID)
                    let completeCatalog = applyCatalog(payload, hostID: hostID)
                    if completeCatalog {
                        if let currentRevision {
                            completeSnapshotRevision[hostID] = currentRevision
                        }
                        catalogRefreshRequired.remove(hostID)
                        dirtyStatusProjects.removeValue(forKey: hostID)
                        settleOwedCatalog(hostID: hostID)
                        lastCatalogPass[hostID] = statusRefreshClock.now()
                        trailingStatusRefresh.removeValue(forKey: hostID)?.cancel()
                        snapshotRepairedCatalog(hostID: hostID)
                    } else {
                        completeSnapshotRevision.removeValue(forKey: hostID)
                        readCatalogAfterSnapshot(hostID: hostID)
                    }
                }
                // Only the WebSocket snapshot lists helper requests; a REST refresh keeps the last list.
                if let requests = payload["helperRequests"] {
                    consumedHelperRequests.prune(at: helperRequestClock.now())
                    hosts[hostID]?.helperRequests = Self.helperRequests(from: requests, hostID: hostID).filter { !consumedHelperRequests.contains($0.requestKey) }
                }
                hosts[hostID]?.helperRoutingRevision = payload["helperRoutingRevision"]?.string
                // Sent only once the desktop has set up its shared lists; until then nothing is pinned or idle.
                // Tier 1 leaves out what the desktop hasn't read yet, so what's here stays.
                if !isTier1 || payload["projectState"] != nil { hosts[hostID]?.projectState = CompanionProjectState.map(from: payload["projectState"]) }
                hosts[hostID]?.projectStateRevision = UUID()
                // Sent on the same condition; until then only quick agents seen exiting are listed.
                if !isTier1 { hosts[hostID]?.finishedQuickAgents = CompanionFinishedRun.desktopLists(payload["finishedQuickAgents"], hostID: hostID) }
                if !isTier1 || payload["idleDays"] != nil { hosts[hostID]?.idleDays = Self.idleDays(from: payload["idleDays"]) }
                if let theme = Self.theme(from: payload["theme"], terminal: payload["terminalColors"]) { hosts[hostID]?.theme = theme }
                refreshHelperRoutingLabels(hostID: hostID)
                if !isTier1, overflowRecoveryTasks[hostID] == nil, let epoch = envelope.controlEpoch,
                   let sequence = envelope.snapshotSequence, !hasQueuedSnapshot(hostID: hostID) {
                    appliedPoints[hostID] = .init(epoch: epoch, sequence: sequence)
                }
                if let theme = hosts[hostID]?.theme {
                    appearanceCache.remember(hostID: hostID, theme: theme, icons: icons)
                }
                emitHosts()
                // Mark this snapshot's catalog work settled before awaiting any optional dispatcher settings HTTP read,
                // so a waiting `refresh(hostID:)` can advance immediately once `applyCatalog` + `helperRequests` are live (#1210).
                if snapshotWork[hostID] == work { snapshotWork.removeValue(forKey: hostID) }
                signalSnapshotSettled(hostID: hostID)
                // If an active refresh pass will still read agentState (for catch-up and/or helper permissions),
                // let that single pass update helper permissions instead of issuing a duplicate read (#1210).
                if helperReadPasses[hostID] == nil {
                    scheduleDispatcherHelperPermissionRead(hostID: hostID)
                }
                let detailedApplyDuration = performanceFirstSegment + CompanionPerformance.synchronousActivity(.snapshotApply, since: performanceSnapshotResume)
                if AnnexDiagnosticsCaptureFence.isCurrent(performanceSnapshotFence) { AnnexPerformanceIngress.shared.snapshotApplied(nanoseconds: detailedApplyDuration) }
                CompanionDetailedPerformance.snapshotApplied(detailedUpdate, nanoseconds: detailedApplyDuration)
                if dispatcherChanged { refreshDispatcherSettings(hostID: hostID) }
            case "project-links:changed":
                pendingTier2[hostID]?.projectLinksChanged = true
                applyProjectLinks(payload, hostID: hostID)
                emitHosts()
            case "helper_routing:changed":
                if let revision = payload["revision"]?.string {
                    hosts[hostID]?.helperRoutingRevision = revision
                    refreshHelperRoutingLabels(hostID: hostID)
                    emitHosts()
                }
            case "theme:changed":
                // The payload is the color set itself, with terminal colors alongside.
                if let theme = Self.theme(from: payload, terminal: payload["terminalColors"]) {
                    pendingTier2[hostID]?.themeChanged = true
                    hosts[hostID]?.theme = theme
                    appearanceCache.remember(hostID: hostID, theme: theme, icons: iconCatalog[hostID] ?? .init())
                    emitHosts()
                }
            case "chat:event":
                guard let agentID = payload["agentId"]?.string, let event = payload["event"] else { return }
                guard let target = target(agentID: agentID, hostID: hostID) else {
                    for target in Array(projections.keys) where target.hostID == hostID && target.agentID == agentID { breakChat(target) }
                    return
                }
                if buffers[target] == nil {
                    guard projectionOrder[hostID, default: .init()].admitChat(event, target: target, projectedSession: projections[target]?.sessionID, hostSequence: envelope.seq) else { return }
                } else if projectionOrder[hostID]?.hasKnownSession(for: target, projectedSession: projections[target]?.sessionID) == true
                            || event["type"]?.string == "session_started" {
                    guard projectionOrder[hostID, default: .init()].admitChat(event, target: target, projectedSession: projections[target]?.sessionID, hostSequence: envelope.seq) else { return }
                } else {
                    guard CompanionHostProjectionOrder.isWellFormedChatEvent(event) else { return }
                }
                if envelope.replayed != true {
                    let context = envelope.tc?.string.flatMap { AnnexTraceContext(traceparent: $0) }
                    streamDiagnostics.receive(event, target: target, context: context, binding: envelope.diagnosticBinding)
                }
                if buffers[target] != nil {
                    buffers[target]?.append(event)
                    bufferHostSequences[target, default: []].append(envelope.seq)
                } else {
                    project(event, target: target, hostSequence: envelope.seq, alreadyAdmitted: true, performanceReceipt: envelope.performanceReceipt)
                }
            case "frame:omitted":
                // Agent text too long for a frame. The chat's next read has it, if it starts from before here.
                if payload["originalType"]?.string == "chat:event", let agentID = payload["agentId"]?.string {
                    for target in Array(projections.keys) where target.hostID == hostID && target.agentID == agentID { breakChat(target) }
                    chatBreaks[hostID] = UUID()
                }
            case "agent:spawned":
                rememberQuick(payload, hostID: hostID)
                scheduleRefresh(hostID: hostID, requireCatalogRead: true)
            case "agent:status", "agent:completed":
                // Read before anything below patches it: the status the row showed until this event.
                let previousStatus = Self.statusAgentID(payload).flatMap { cachedStatus(agentID: $0, hostID: hostID) }
                if envelope.type == "agent:completed" { rememberExit(payload, hostID: hostID) }
                rememberDispatcherStatus(payload, hostID: hostID)
                if let agentID = Self.statusAgentID(payload), let target = target(agentID: agentID, hostID: hostID) {
                    let status = CompanionChatProjector.status(payload["status"]?.string, detailed: payload["detailedStatus"])
                    // Desktop lifecycle status is coarser than the chat stream.
                    // Keep an outstanding question/approval visible until its
                    // authoritative chat event resolves it or the agent stops.
                    let pendingInteraction = projections[target]?.status == .waiting || projections[target]?.status == .approval
                    if status == .sleeping {
                        // The agent's process exited. Its chat's own end (stopped, failed) says more, when it came first.
                        if projections[target]?.isAwake == true { projections[target]?.endSession(.sleeping) }
                        // session_ended clears live capabilities. Recheck the desktop's canStart permission so an
                        // already-open durable chat can offer Wake again without being closed and reopened.
                        if projections[target] != nil, !readOnly.contains(target) {
                            Task { [weak self] in await self?.refreshWakePermission(for: target) }
                        }
                    } else if Self.isAwakeSignal(payload) {
                        // It doesn't say what the agent is doing: an awake chat keeps its status, and one left
                        // starting or failed is now idle.
                        if projections[target]?.status == .starting || projections[target]?.status == .failed {
                            applyStatus(.idle, to: target, pendingInteraction: false)
                        }
                    } else {
                        applyStatus(status, to: target, pendingInteraction: pendingInteraction)
                    }
                }
                // Show the new status now, from the cached catalog row; the slow safety refresh fills in the rest. A
                // completion can change more than the status (a quick agent's exit), and an agent with no cached row
                // has nothing to patch: both refresh at once. So does a lifecycle change (waking, sleeping, failing,
                // starting), which moves row fields a status patch can't fill: execution mode, session.
                let patchedProjects = envelope.type == "agent:status" ? patchCatalogStatus(payload, hostID: hostID) : nil
                let lifecycle = Self.crossesLifecycle(from: previousStatus, to: payload["status"]?.string)
                if let patchedProjects, !lifecycle {
                    scheduleStatusRefresh(hostID: hostID, projectIDs: patchedProjects)
                } else {
                    scheduleRefresh(hostID: hostID, requireCatalogRead: true)
                }
            case "agent:deleted": scheduleRefresh(hostID: hostID, requireCatalogRead: true)
            case "agent-artifact:changed":
                guard capabilities[hostID]?.supportsAgentArtifacts == true,
                      let change = AnnexAgentArtifact.Change.decode(payload) else { return }
                emit(.agentArtifact(hostID: hostID, change))
            case "dispatcher:changed":
                let structuralChange = applyDispatcherChange(
                    enabled: payload["enabled"].boolValue == true,
                    agentID: payload["agentId"]?.string,
                    agent: payload["agent"],
                    voiceCallActive: payload["voiceCallActive"]?.boolOrNil,
                    hostID: hostID
                )
                if structuralChange {
                    scheduleRefresh(hostID: hostID, requireCatalogRead: true)
                    refreshDispatcherSettings(hostID: hostID, force: true)
                }
            case "dispatcher:presence":
                applyDispatcherPresence(payload, hostID: hostID)
                emitHosts()
            case "permission:request", "permission:response":
                // A Dispatcher helper's requests are known only from `agentState`; read it again.
                scheduleDispatcherHelperPermissionRead(hostID: hostID)
            default:
                // Replayed voice events describe a call that may be long over; only live ones count.
                if envelope.replayed == true { break }
                if CompanionVoiceGroupWire.isSnapshotEvent(envelope.type) {
                    onVoiceGroupSnapshot?(hostID, payload)
                } else if let event = CompanionVoiceWire.event(type: envelope.type, payload: payload) {
                    onVoiceEvent?(hostID, event)
                }
            }
        }
    }

    private func hasPendingSnapshot(hostID: String) -> Bool {
        snapshotWork[hostID] != nil || hasQueuedSnapshot(hostID: hostID)
    }
    private func hasQueuedSnapshot(hostID: String) -> Bool {
        pendingEvents[hostID]?.contains { event in
            if case .message(let envelope) = event { return envelope.isBaseline }
            return false
        } == true
    }

    // MARK: Two-tier snapshot and entity patches (`progressiveSnapshot`)

    private func awaitTier2(of envelope: AnnexEnvelope, payload: AnnexJSON, revision: UUID, hostID: String) {
        guard let id = payload["snapshotId"]?.string, let generation = eventGenerations[hostID] else { return }
        var pending = CompanionPendingTier2(snapshotID: id, revision: revision, activeIDs: CompanionProgressiveSnapshot.agentIDs(payload["activeAgents"]))
        if let epoch = envelope.controlEpoch, let sequence = envelope.snapshotSequence { pending.point = .init(epoch: epoch, sequence: sequence) }
        pendingTier2[hostID] = pending
        tier2Deadlines[hostID] = statusRefreshClock.timer.after(Self.tier2WaitBound) { [weak self] in
            guard let self, self.eventGenerations[hostID] == generation, self.pendingTier2[hostID]?.snapshotID == id else { return }
            self.tier2Deadlines.removeValue(forKey: hostID)
            self.scheduleRefresh(hostID: hostID, requireCatalogRead: true)
        }
    }
    private func forgetPendingTier2(hostID: String) {
        pendingTier2.removeValue(forKey: hostID)
        tier2Deadlines.removeValue(forKey: hostID)?.cancel()
    }

    /// The rest of the snapshot whose Tier 1 was applied: never over anything that arrived since, and only while that
    /// Tier 1 is still the latest baseline of this connection. What it leaves out for size stays as it is.
    private func applyTier2(_ envelope: AnnexEnvelope, payload: AnnexJSON, hostID: String) async {
        func isAwaited() -> Bool {
            guard let pending = pendingTier2[hostID], hosts[hostID] != nil else { return false }
            return pending.snapshotID == payload["snapshotId"]?.string && pending.revision == projectionOrder[hostID]?.snapshotRevision
        }
        guard isAwaited(), let generation = eventGenerations[hostID] else { return }
        let token = projectionOrder[hostID]?.token
        var icons = iconCatalog[hostID] ?? .init()
        if payload["iconRefs"] != nil {
            icons = await icons.applyingSnapshot(envelope, host: hostID, store: iconStore)
            guard eventGenerations[hostID] == generation, projectionOrder[hostID]?.token == token, isAwaited() else { return }
            iconCatalog[hostID] = icons
        }
        guard let pending = pendingTier2[hostID], let catalog = lastCatalog[hostID] else { return }
        hosts[hostID]?.snapshotTruncationNotice = CompanionIconCatalog.omissionNotice(envelope)
        if payload["groupProjects"] != nil {
            applyGroupProjects(payload["groupProjects"], hostID: hostID)
        } else if hosts[hostID]?.groupProjects == nil, let retired = retiredGroupProjects[hostID] {
            hosts[hostID]?.groupProjects = retired.groups
            hosts[hostID]?.groupProjectsError = retired.error
        }
        retiredGroupProjects.removeValue(forKey: hostID)
        if !pending.projectLinksChanged, payload["projectLinks"] != nil { applyProjectLinks(payload, hostID: hostID) }
        if payload["ptyHost"] != nil { applyPtyHost(payload["ptyHost"], hostID: hostID) }
        if payload["finishedQuickAgents"] != nil {
            hosts[hostID]?.finishedQuickAgents = CompanionFinishedRun.desktopLists(payload["finishedQuickAgents"], hostID: hostID)
        }
        if !pending.themeChanged, var theme = Self.theme(from: payload["theme"]) {
            // It comes without the terminal's colors, which belong to the theme already here if that is the same one.
            if let current = hosts[hostID]?.theme {
                theme.terminalSource = current.terminalSource
                if theme != current { theme.terminalSource = nil }
            }
            hosts[hostID]?.theme = theme
        }
        if let theme = hosts[hostID]?.theme { appearanceCache.remember(hostID: hostID, theme: theme, icons: icons) }

        let hasAgents: Bool
        if case .object? = payload["sleepingAgents"] { hasAgents = true } else { hasAgents = pending.rereadCatalog }
        var completed = CompanionProgressiveSnapshot.completing(catalog, with: payload, pending: pending)
        if !pending.rereadCatalog { completed = catalogPatches[hostID]?.applied(to: completed) ?? completed }
        if case .object(var object) = completed, let orchestrators = payload["orchestrators"] {
            object["orchestrators"] = orchestrators
            completed = .object(object)
        }
        if hasAgents { partialCatalogs.remove(hostID) }
        forgetPendingTier2(hostID: hostID)
        if applyCatalog(completed, hostID: hostID), hasAgents {
            completeSnapshotRevision[hostID] = pending.revision
            // A read asked for since, such as for a new agent, is still owed.
            if !catalogRefreshRequired.contains(hostID) {
                settleOwedCatalog(hostID: hostID)
                snapshotRepairedCatalog(hostID: hostID)
            }
        } else {
            scheduleRefresh(hostID: hostID, requireCatalogRead: true)
        }
        if !hasQueuedSnapshot(hostID: hostID) { appliedPoints[hostID] = pending.point }
        emitHosts()
    }

    /// One agent or project as it is now, or gone. A patch this version can't read leaves the catalog to be read.
    private func applyEntityPatch(_ payload: AnnexJSON, type: String, hostID: String) {
        guard let patch = CompanionEntityPatch(type: type, payload: payload), let catalog = lastCatalog[hostID] else {
            scheduleRefresh(hostID: hostID, requireCatalogRead: true)
            return
        }
        catalogPatchSequence += 1
        catalogPatches[hostID, default: .init()].note(patch, sequence: catalogPatchSequence)
        lastCatalog[hostID] = patch.applied(to: catalog)
        switch patch.entity {
        case .agent(_, let id):
            if let row = patch.row, case .object(var dispatcher)? = dispatcherCatalog[hostID], dispatcher["agent"]?["id"]?.string == id {
                dispatcher["agent"] = row
                dispatcherCatalog[hostID] = .object(dispatcher)
            }
        case .project(let id):
            // A missing quick list in the catalog falls back to this live cache, even after recreation.
            if patch.row == nil, case .object(var quick)? = quickCatalog[hostID] {
                quick.removeValue(forKey: id)
                quickCatalog[hostID] = .object(quick)
            }
            // Nil until the desktop shares its pins: there is nothing to patch yet.
            guard let states = hosts[hostID]?.projectState else { break }
            hosts[hostID]?.projectState?[id] = patch.row.flatMap { CompanionProjectState.patched($0, was: states[id]) }
            hosts[hostID]?.projectStateRevision = UUID()
        }
        scheduleCatalogRebuild(hostID: hostID)
    }

    private func applyPtyHost(_ value: AnnexJSON?, hostID: String) {
        if value?["platform"]?.string == "win32" { windowsHosts.insert(hostID) } else { windowsHosts.remove(hostID) }
    }

    private func signalSnapshotSettled(hostID: String) {
        guard let waiters = snapshotWaiters.removeValue(forKey: hostID) else { return }
        for continuation in waiters.values { continuation.finish() }
    }

    /// Waits for queued/in-flight WebSocket snapshot work to settle before deciding whether a REST catalog
    /// read is needed, bounded by `timeout` so a stalled icon store or `network:changed` handler falls back to
    /// REST instead of blocking `.connected` indefinitely (#1210).
    private func waitForPendingSnapshot(hostID: String, generation: UUID, timeout: Duration) async {
        guard hasPendingSnapshot(hostID: hostID), eventGenerations[hostID] == generation, !isSuspended else { return }
        let id = UUID()
        let stream = AsyncStream<Void> { continuation in
            snapshotWaiters[hostID, default: [:]][id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.snapshotWaiters[hostID]?.removeValue(forKey: id)
                }
            }
        }
        if !hasPendingSnapshot(hostID: hostID) {
            snapshotWaiters[hostID]?.removeValue(forKey: id)?.finish()
            return
        }
        let timer = Task { @MainActor [weak self, clock = statusRefreshClock.timer] in
            try? await clock.sleep(timeout)
            self?.snapshotWaiters[hostID]?.removeValue(forKey: id)?.finish()
        }
        defer { timer.cancel() }
        for await _ in stream {}
    }

    private func refresh(hostID: String, forceCatalogRead: Bool = false) async {
        let detailedStart = CompanionDetailedPerformance.begin(); CompanionDetailedPerformance.refresh(.fullCatalog, .started)
        defer { CompanionDetailedPerformance.refresh(.fullCatalog, .completed, since: detailedStart) }
        guard let transport = transports[hostID], let generation = eventGenerations[hostID], !isSuspended else { return }
        if forceCatalogRead { catalogRefreshRequired.insert(hostID) }
        let pass = UUID()
        helperReadPasses[hostID, default: []].insert(pass)
        func finishHelperStep() {
            helperReadPasses[hostID]?.remove(pass)
            if helperReadPasses[hostID]?.isEmpty == true { helperReadPasses.removeValue(forKey: hostID) }
        }
        // Only a scheduled pass takes on a snapshot's read. A forced one ends with its caller, who may be cancelled.
        if !forceCatalogRead { catalogReadAsked[hostID] = catalogReadAsked[hostID] ?? false }
        defer {
            // Only a pass that ended early and wasn't retired can still owe its snapshot a read.
            if !forceCatalogRead, helperReadPasses[hostID]?.contains(pass) == true,
               catalogReadAsked.removeValue(forKey: hostID) == true {
                scheduleRefresh(hostID: hostID, requireCatalogRead: true)
            }
            finishHelperStep()
        }
        let readToken = historyReadTokens[hostID]
        let hostToken = projectionOrder[hostID]?.token
        var refreshToken = hostToken
        let voiceSeqBeforeRead = dispatcherVoiceUpdateSequence[hostID] ?? 0
        let priorEpoch = capabilities[hostID]?.epoch
        // A resume leaves nothing to load first: what doesn't come with it is read once connected.
        let isResumed = resumedPasses.remove(hostID) != nil
        var readsNetwork = false
        do {
            // A connection's first pass reuses the document the connect itself just read (#1097).
            let connectCaps: AnnexJSON?
            if let saved = pendingConnectCapabilities.removeValue(forKey: hostID), saved.generation == generation {
                connectCaps = saved.value
            } else {
                connectCaps = await transport.takeConnectCapabilities()
            }
            let rawCaps: AnnexJSON? = if let connectCaps { connectCaps } else { try? await transport.read(.capabilities) }
            guard !Task.isCancelled, eventGenerations[hostID] == generation, !isSuspended else { return }
            guard projectionOrder[hostID]?.token == hostToken else {
                if let connectCaps { pendingConnectCapabilities[hostID] = (generation, connectCaps) }
                fullRefreshRequested.insert(hostID)
                refreshAgain.insert(hostID)
                return
            }
            let headerClient = await transport.desktopClientInfo()
            let desktopClient = (try? rawCaps?["client"]?.decode(AnnexPeerClientInfo.self)) ?? headerClient
            guard !Task.isCancelled, eventGenerations[hostID] == generation, !isSuspended else { return }
            guard projectionOrder[hostID]?.token == hostToken else {
                if let connectCaps { pendingConnectCapabilities[hostID] = (generation, connectCaps) }
                fullRefreshRequested.insert(hostID)
                refreshAgain.insert(hostID)
                return
            }
            hosts[hostID]?.desktopClient = desktopClient
            emitHosts()
            let newCapabilities = rawCaps == nil ? capabilities[hostID]
                : (rawCaps?["controlAvailable"]).boolValue == true ? try rawCaps?.decode(AnnexCapabilities.self) : nil
            // Capabilities (epoch, commands, features) apply before the catalog reads, so the open conversation can
            // reload its history now, under this connection's capabilities, instead of after every project's agents.
            if rawCaps != nil {
                let token = projectionOrder[hostID]?.token
                guard projectionOrder[hostID, default: .init()].observeControlEpoch(newCapabilities?.epoch) else { return }
                if projectionOrder[hostID]?.token != token { retireProjectionReads(hostID: hostID) }
                knownCapabilities.insert(hostID)
                if capabilities[hostID]?.epoch != newCapabilities?.epoch {
                    retireRemoteReads(hostID: hostID)
                    clearFullReviews(hostID: hostID)
                    if let nextEpoch = newCapabilities?.epoch, let previousEpoch = hosts[hostID]?.controlEpoch, previousEpoch != nextEpoch {
                        let old = savedCommands.keys.filter { $0.hostID == hostID }
                        expiredCommandIDs.formUnion(old)
                        for key in old { savedCommands[key] = nil }
                        resolvedGrantRequests[hostID] = nil
                        dismissedArtifactPresentations[hostID] = nil
                        updateEpochChanged.insert(hostID)
                        if snapshotEpochs[hostID] != newCapabilities?.epoch {
                            hosts[hostID]?.groupProjects = nil
                            hosts[hostID]?.groupProjectsError = nil
                            hosts[hostID]?.appUpdate = nil
                            hosts[hostID]?.grantRequests = []
                            hosts[hostID]?.artifactPresentations = []
                        }
                    }
                }
                if capabilities[hostID]?.providerControlV2 != newCapabilities?.providerControlV2
                    || capabilities[hostID]?.providerStartV2 != newCapabilities?.providerStartV2
                    || capabilities[hostID]?.providerControlV2Advertised != newCapabilities?.providerControlV2Advertised {
                    // Separate from connection generation: even withdraw→restore on the same
                    // epoch cannot revive an old witness without a new host read.
                    providerV2CapabilityRevisions[hostID] = UUID()
                }
                capabilities[hostID] = newCapabilities
                if let epoch = newCapabilities?.epoch { hosts[hostID]?.controlEpoch = epoch }
                hosts[hostID]?.freshensQuietly = newCapabilities?.supportsProgressiveSnapshot == true
                hosts[hostID]?.canControl = newCapabilities != nil
                hosts[hostID]?.artifactPresentationsSupported = newCapabilities?.supportsArtifactPresentations == true
                reconcileUpdateOutcome(hostID: hostID)
                if case .bool(let enabled)? = rawCaps?["richContent"]?["enabled"] {
                    hosts[hostID]?.richContentAvailable = enabled
                } else {
                    hosts[hostID]?.richContentAvailable = nil
                }
                hosts[hostID]?.providerV2Advertised = newCapabilities?.providerControlV2Advertised == true
                hosts[hostID]?.providerApplyV2 = newCapabilities?.supportsProviderApplyV2 == true ? newCapabilities?.providerControlV2 : nil
                hosts[hostID]?.providerStartV2 = newCapabilities?.supportsProviderStartV2 == true ? newCapabilities?.providerStartV2 : nil
                hosts[hostID]?.attachments = newCapabilities.flatMap(Self.attachmentLimits)
                hosts[hostID]?.helperRouting = newCapabilities?.supportsHelperRouting == true ? newCapabilities?.helperRouting : nil
                if newCapabilities?.supportsHelperRouting != true {
                    hosts[hostID]?.helperRoutingLabels = [:]
                    hosts[hostID]?.helperRoutingRevision = nil
                    helperLabelsCache[hostID] = nil
                }
                if newCapabilities == nil {
                    hosts[hostID]?.dispatcherHelperPermissions = []
                    hosts[hostID]?.projectLinks = nil
                    hosts[hostID]?.projectLinksError = nil
                    hosts[hostID]?.dispatcherSettings = nil
                    hosts[hostID]?.dispatcherPresence = nil
                }
                hosts[hostID]?.terminal = Self.terminalSupport(newCapabilities)
                if let dispatcher = newCapabilities?.dispatcher {
                    dispatcherEnabled[hostID] = dispatcher.enabled
                    if !dispatcher.enabled {
                        dropDispatcher(hostID: hostID)
                    } else if connectCaps != nil {
                        if dispatcherVoiceCallActive[hostID] == nil,
                           (dispatcherVoiceUpdateSequence[hostID] ?? 0) == voiceSeqBeforeRead {
                            dispatcherVoiceCallActive[hostID] = dispatcher.voiceCallActive
                        }
                    } else if (dispatcherVoiceUpdateSequence[hostID] ?? 0) == voiceSeqBeforeRead
                                || priorEpoch != newCapabilities?.epoch {
                        dispatcherVoiceCallActive[hostID] = dispatcher.voiceCallActive
                    }
                    if hosts[hostID]?.dispatcher != nil {
                        hosts[hostID]?.dispatcher = dispatcherState(hostID: hostID, icons: iconCatalog[hostID]?.agents, meta: nil)
                    }
                } else {
                    dispatcherEnabled[hostID] = nil
                    clearDispatcherVoiceCallActive(hostID: hostID)
                    dropDispatcher(hostID: hostID)
                }
                if let routes = try? rawCaps?["routes"]?.decode(AnnexCapabilities.Routes.self) { onRoutes?(hostID, routes) }
            }
            // This pass connects on the document from before the break; another one after it reads the new one.
            if staleCapabilities.remove(hostID) != nil, connectCaps != nil { scheduleRefresh(hostID: hostID) }
            // Only this pass's own synchronizing period, and only with a fresh mobile capability document.
            if rawCaps != nil, newCapabilities != nil, readToken != nil, historyReadTokens[hostID] == readToken,
               hosts[hostID]?.connection == .synchronizing, hosts[hostID]?.historyReadable == false {
                hosts[hostID]?.historyReadable = true
                emitHosts()
            }
            readsNetwork = newCapabilities?.supportsNetwork == true
            // The token after this pass applied its capabilities, which may have moved the epoch.
            refreshToken = projectionOrder[hostID]?.token
            // Never mark the host `.connected` before a queued/in-flight WebSocket snapshot finishes
            // `applyCatalog`, so cold-launch preference pruning and notice reconciliation never see an
            // empty catalog (#1210). Also wait on forced reads so pre-command snapshots drain first,
            // bounded by `pendingSnapshotWaitBound` so a stalled icon actor falls back to REST cleanly.
            let snapshotWaitDeadline = statusRefreshClock.now() + Self.pendingSnapshotWaitBound
            while hasPendingSnapshot(hostID: hostID) {
                let remaining = snapshotWaitDeadline - statusRefreshClock.now()
                guard remaining > .zero else { break }
                await waitForPendingSnapshot(hostID: hostID, generation: generation, timeout: remaining)
                guard !Task.isCancelled, eventGenerations[hostID] == generation, !isSuspended else { return }
                guard projectionOrder[hostID]?.token == refreshToken else {
                    fullRefreshRequested.insert(hostID)
                    refreshAgain.insert(hostID)
                    return
                }
            }
            if !forceCatalogRead { catalogReadAsked.removeValue(forKey: hostID) }
            let snapshotRevision = projectionOrder[hostID]?.snapshotRevision
            // Only skip REST `projects` + `agents` once a complete WebSocket snapshot (or prior REST fallback)
            // has already covered this exact `snapshotRevision` and no caller/event requires a REST pass (#1210).
            // Tier 1 has all it takes to work with this computer, and Tier 2 brings the rest.
            let tier1CoversCatalog = !forceCatalogRead && !catalogRefreshRequired.contains(hostID)
                && snapshotRevision != nil && pendingTier2[hostID]?.revision == snapshotRevision
            let snapshotCoversCatalog = tier1CoversCatalog || !forceCatalogRead
                && !catalogRefreshRequired.contains(hostID)
                && hosts[hostID]?.hasLoadedCatalog == true
                && snapshotRevision != nil
                && (completeSnapshotRevision[hostID] == snapshotRevision
                    || restFallbackSnapshotRevision[hostID] == snapshotRevision)
            // A failure that keeps the loaded catalog. The pass still catches up and connects, then retries the read (#1349).
            var catalogError: (any Error)?
            if !snapshotCoversCatalog {
                // Only clear dirty status projects and trailing safety refresh when a full REST pass actually runs.
                lastCatalogPass[hostID] = statusRefreshClock.now()
                trailingStatusRefresh.removeValue(forKey: hostID)?.cancel()
                dirtyStatusProjects.removeValue(forKey: hostID)
                let patchMark = catalogPatchSequence
                AnnexPerformanceIngress.shared.restRefresh()
                do {
                    let rawProjects = try await transport.read(.projects)
                    let projects = rawProjects["projects"] ?? rawProjects
                    let read = try await Self.readAgents(Optional(projects).arrayValue, transport: transport)
                    guard !Task.isCancelled, eventGenerations[hostID] == generation, !isSuspended else { return }
                    guard projectionOrder[hostID]?.token == refreshToken else { fullRefreshRequested.insert(hostID); refreshAgain.insert(hostID); return }
                    // With no earlier rows to keep, a project that couldn't be read would show as having no agents.
                    if let error = read.firstFailure, !hasCatalogToKeep(hostID: hostID) { throw error }
                    let timedOutPendingSnapshot = hasPendingSnapshot(hostID: hostID) && statusRefreshClock.now() >= snapshotWaitDeadline
                    if projectionOrder[hostID]?.snapshotRevision == snapshotRevision,
                       (forceCatalogRead || !hasPendingSnapshot(hostID: hostID) || hosts[hostID]?.hasLoadedCatalog != true || timedOutPendingSnapshot) {
                        catalogRefreshRequired.remove(hostID)
                        // Status events that arrived during the read are newer than it; older ones it already reflects.
                        var catalog = Self.catalog(projects: projects, read: read, keeping: lastCatalog[hostID], quickAgents: quickCatalog[hostID])
                        catalog = catalogPatches[hostID]?.applied(to: catalog, after: patchMark) ?? catalog
                        settlePatches(read, through: patchMark, hostID: hostID)
                        if read.firstFailure == nil { partialCatalogs.remove(hostID) }
                        applyCatalog(catalog, hostID: hostID)
                        catalogError = read.firstFailure
                        // Record that a fresher REST catalog already covered this stalled `snapshotRevision` so a
                        // late-arriving snapshot for the same revision does not regress rows or double-apply (#1210).
                        if let snapshotRevision, catalogError == nil, hasPendingSnapshot(hostID: hostID) {
                            restFallbackSnapshotRevision[hostID] = snapshotRevision
                        }
                    }
                } catch {
                    guard !Task.isCancelled, eventGenerations[hostID] == generation, !isSuspended else { return }
                    guard projectionOrder[hostID]?.token == refreshToken else { fullRefreshRequested.insert(hostID); refreshAgain.insert(hostID); return }
                    // A host already shown as failed, such as after a refused pairing, needs a successful read to connect.
                    if case .failed? = hosts[hostID]?.connection { throw error }
                    guard hasCatalogToKeep(hostID: hostID), !Self.refusesAccess(error) else { throw error }
                    catalogError = error
                }
            }
            if tier1CoversCatalog {
                // Usable now. Chat statuses and the Dispatcher's helper requests follow.
                hosts[hostID]?.connection = .connected
                endReconnectPresentation(hostID: hostID)
                emitHosts()
            }
            let helperReadToken: UUID? = (needsCatchUp.contains(hostID) && newCapabilities != nil) ? UUID() : nil
            if let helperReadToken { helperPermissionReads[hostID] = helperReadToken }
            var refreshedAgentState: AnnexJSON?
            var catchUpAttemptedAgentState = false
            if needsCatchUp.contains(hostID) {
                // A failed catch-up keeps the catalog's statuses and runs again on the next refresh.
                catchUpAttemptedAgentState = projections.keys.contains { $0.hostID == hostID } && capabilities[hostID] != nil
                do {
                    let state = try await catchUp(hostID: hostID, transport: transport)
                    guard !Task.isCancelled, eventGenerations[hostID] == generation, !isSuspended else { return }
                    guard projectionOrder[hostID]?.token == refreshToken else { fullRefreshRequested.insert(hostID); refreshAgain.insert(hostID); return }
                    needsCatchUp.remove(hostID)
                    refreshedAgentState = state
                } catch {
                    guard !Task.isCancelled, eventGenerations[hostID] == generation, !isSuspended else { return }
                    guard projectionOrder[hostID]?.token == refreshToken else { fullRefreshRequested.insert(hostID); refreshAgain.insert(hostID); return }
                    if let helperReadToken, helperPermissionReads[hostID] == helperReadToken {
                        helperPermissionReads[hostID] = nil
                    }
                }
            }
            // Any snapshot arriving after this point should schedule its own helper-permission read.
            finishHelperStep()
            if newCapabilities != nil {
                if let state = refreshedAgentState {
                    // Apply catchUp's agentState response only if no newer live permission:request read superseded it (#1210).
                    if let helperReadToken, helperPermissionReads[hostID] == helperReadToken {
                        helperPermissionReads[hostID] = nil
                        applyDispatcherHelperPermissions(state, hostID: hostID, emit: false)
                    }
                } else if isResumed {
                    scheduleDispatcherHelperPermissionRead(hostID: hostID)
                } else if !catchUpAttemptedAgentState {
                    if helperReadToken == nil || helperPermissionReads[hostID] == helperReadToken {
                        await readDispatcherHelperPermissions(hostID: hostID)
                        guard !Task.isCancelled, eventGenerations[hostID] == generation, !isSuspended else { return }
                    }
                }
            }
            guard projectionOrder[hostID]?.token == refreshToken else { fullRefreshRequested.insert(hostID); refreshAgain.insert(hostID); return }
            hosts[hostID]?.connection = .connected
            if let catalogError { recordCatalogFailure(catalogError, hostID: hostID) } else { cancelCatalogRetry(hostID: hostID); settleOwedCatalog(hostID: hostID) }
            endReconnectPresentation(hostID: hostID)
            // Kept for a launch that finds this computer already off, in case nothing gets to stamp the loss.
            lastSeenCache.remember(hostID: hostID, date: reconnectClock.now())
            refreshHelperRoutingLabels(hostID: hostID)
        } catch {
            guard !Task.isCancelled, eventGenerations[hostID] == generation, !isSuspended else { return }
            guard projectionOrder[hostID]?.token == refreshToken else { fullRefreshRequested.insert(hostID); refreshAgain.insert(hostID); return }
            recordCatalogFailure(error, hostID: hostID)
            // The connection itself is live, so losing it later earns its own brief reconnect.
            endReconnectPresentation(hostID: hostID)
        }
        emitHosts()
        // Membership doesn't depend on the catalog, so a pass that couldn't load one still reconciles it.
        if readsNetwork { scheduleNetworkRead(hostID: hostID) }
    }

    /// Reads and reconciles a host's network membership outside the refresh: nothing on screen waits for it.
    private func scheduleNetworkRead(hostID: String) {
        guard networkTasks[hostID] == nil else { networkTasks[hostID]?.again = true; return }
        guard let generation = eventGenerations[hostID], !isSuspended else { return }
        let id = UUID()
        let task = Task { [weak self] in
            while await self?.readNetwork(hostID: hostID, generation: generation, id: id) == true {}
            if self?.networkTasks[hostID]?.token == id { self?.networkTasks.removeValue(forKey: hostID) }
        }
        networkTasks[hostID] = (id, false, task)
    }
    /// One read and reconcile. True when another is needed: a refresh asked for one meanwhile, or the desktop's epoch or
    /// connection moved during the read, which makes the view it returned stale.
    private func readNetwork(hostID: String, generation: UUID, id: UUID) async -> Bool {
        func isCurrent() -> Bool {
            !Task.isCancelled && eventGenerations[hostID] == generation && !isSuspended && networkTasks[hostID]?.token == id
        }
        guard isCurrent(), let transport = transports[hostID] else { return false }
        networkTasks[hostID]?.again = false
        let token = projectionOrder[hostID]?.token
        let raw = try? await transport.read(.network)
        guard isCurrent() else { return false }
        guard projectionOrder[hostID]?.token == token else { return true }
        if let snapshot = try? raw?.decode(AnnexNetworkSnapshot.self) { await onNetwork?(hostID, snapshot) }
        return isCurrent() && networkTasks[hostID]?.again == true
    }

    /// Targeted safety refresh for projects whose agents received patched non-lifecycle status events (#1210).
    /// Avoids re-reading capabilities, network, projects, unaffected projects' agents, and agentState.
    private func refreshDirtyProjects(hostID: String, projectIDs: [String]) async {
        let detailedStart = CompanionDetailedPerformance.begin(); CompanionDetailedPerformance.refresh(.dirtyProject, .started)
        defer { CompanionDetailedPerformance.refresh(.dirtyProject, .completed, since: detailedStart) }
        guard let transport = transports[hostID], let generation = eventGenerations[hostID], !isSuspended else { return }
        let refreshToken = projectionOrder[hostID]?.token
        let snapshotRevision = projectionOrder[hostID]?.snapshotRevision
        let patchMark = catalogPatchSequence
        do {
            let targetProjects = projectIDs.map { AnnexJSON.object(["id": .string($0)]) }
            let read = try await Self.readAgents(targetProjects, transport: transport)
            guard !Task.isCancelled, eventGenerations[hostID] == generation, !isSuspended else { return }
            guard projectionOrder[hostID]?.token == refreshToken else {
                fullRefreshRequested.insert(hostID)
                refreshAgain.insert(hostID)
                return
            }
            // A project removed on the desktop since the last full pass falls back to a full catalog refresh.
            guard read.missing.isEmpty else {
                fullRefreshRequested.insert(hostID)
                catalogRefreshRequired.insert(hostID)
                refreshAgain.insert(hostID)
                return
            }
            guard projectionOrder[hostID]?.snapshotRevision == snapshotRevision,
                  !hasPendingSnapshot(hostID: hostID),
                  case .object(var catalogObject)? = lastCatalog[hostID] else { return }
            var agentsMap: [String: AnnexJSON] = if case .object(let existing)? = catalogObject["agents"] { existing } else { [:] }
            var refreshedAgentIDs: Set<String> = []
            for (projectID, rows) in read.agents {
                for oldRow in agentsMap[projectID].arrayValue {
                    if let id = oldRow["id"]?.string { refreshedAgentIDs.insert(id) }
                }
                for newRow in Optional(rows).arrayValue {
                    if let id = newRow["id"]?.string { refreshedAgentIDs.insert(id) }
                }
                agentsMap[projectID] = rows
            }
            catalogObject["agents"] = .object(agentsMap)
            // Prune stale snapshot `agentsMeta` entries for refreshed projects so old meta cannot override fresh rows (#1210).
            if case .object(var meta)? = catalogObject["agentsMeta"], !refreshedAgentIDs.isEmpty {
                for id in refreshedAgentIDs { meta.removeValue(forKey: id) }
                catalogObject["agentsMeta"] = .object(meta)
            }
            if let quick = quickCatalog[hostID] { catalogObject["quickAgents"] = quick }
            var catalog = AnnexJSON.object(catalogObject)
            catalog = catalogPatches[hostID]?.applied(to: catalog, after: patchMark) ?? catalog
            settlePatches(read, through: patchMark, agents: refreshedAgentIDs, hostID: hostID)
            applyCatalog(catalog, hostID: hostID)
            // Projects that couldn't be read keep their rows, and a full pass retries them (#1349).
            if let error = read.firstFailure { recordCatalogFailure(error, hostID: hostID) }
            emitHosts()
        } catch {
            // Only cancellation ends the read as a whole, except a refusal of this pairing.
            guard !(error is CancellationError), !Task.isCancelled, eventGenerations[hostID] == generation, !isSuspended else { return }
            guard projectionOrder[hostID]?.token == refreshToken else {
                fullRefreshRequested.insert(hostID)
                refreshAgain.insert(hostID)
                return
            }
            recordCatalogFailure(error, hostID: hostID)
            emitHosts()
        }
    }

    /// Patches a read already reflects. While Tier 2 is on its way, those of agents the read left out are still needed:
    /// it may have been built before them.
    private func settlePatches(_ read: AgentsRead, through mark: UInt64, agents: Set<String>? = nil, hostID: String) {
        guard pendingTier2[hostID] != nil, agents != nil || read.firstFailure != nil else {
            if agents == nil { pendingTier2[hostID]?.rereadCatalog = true }
            catalogPatches[hostID]?.settle(through: mark)
            return
        }
        pendingTier2[hostID]?.rereadProjects.formUnion(read.agents.keys)
        catalogPatches[hostID]?.settle(through: mark, agents: agents ?? CompanionProgressiveSnapshot.agentIDs(.object(read.agents)),
                                       projects: Set(read.agents.keys))
    }

    /// Enough concurrent per-project reads to hide round trips without crowding the desktop or the phone's connection pool.
    nonisolated static let agentsReadConcurrency = 4
    /// One pass over projects' agents. A project is in exactly one of `agents`, `missing` and `failed`.
    nonisolated struct AgentsRead: Sendable {
        var agents: [String: AnnexJSON] = [:]
        /// Answered 404: deleted on the desktop after the project list was read.
        var missing: Set<String> = []
        /// Couldn't be read this time.
        var failed: Set<String> = []
        /// The first failure in project order.
        var firstFailure: (any Error)?
    }
    /// Every project's agents, at most `agentsReadConcurrency` reads at a time. Results merge in project order, so a
    /// repeated project id resolves exactly as a serial loop would (the later one wins). One project's failure doesn't
    /// stop the others (#1349). Cancellation, or a desktop that refuses this pairing, throws and cancels the rest.
    nonisolated static func readAgents(_ projects: [AnnexJSON], transport: any AnnexTransporting,
                                       limit: Int = agentsReadConcurrency) async throws -> AgentsRead {
        let ids = projects.compactMap { project -> String? in
            guard let id = project["id"]?.string, !id.isEmpty else { return nil }
            return id
        }
        var results = [Result<AnnexJSON, any Error>?](repeating: nil, count: ids.count)
        try await withThrowingTaskGroup(of: (Int, Result<AnnexJSON, any Error>).self) { group in
            var next = 0
            func add() {
                let index = next, id = ids[index]
                next += 1
                group.addTask {
                    do { return (index, .success(try await transport.read(.agents(projectID: id)))) }
                    catch {
                        try Task.checkCancellation()
                        if error is CancellationError || refusesAccess(error) { throw error }
                        return (index, .failure(error))
                    }
                }
            }
            while next < min(max(1, limit), ids.count) { add() }
            while let (index, result) = try await group.next() {
                results[index] = result
                if next < ids.count { add() }
            }
        }
        var read = AgentsRead()
        for (index, id) in ids.enumerated() {
            if case .success(let result)? = results[index] { read.agents[id] = result["agents"] ?? result }
        }
        for (index, id) in ids.enumerated() where read.agents[id] == nil {
            guard case .failure(let error)? = results[index] else { continue }
            if case AnnexTransportError.rejected(status: 404, code: _, message: _) = error { read.missing.insert(id); continue }
            read.failed.insert(id)
            if read.firstFailure == nil { read.firstFailure = error }
        }
        read.failed.subtract(read.missing)
        return read
    }
    /// The catalog a full pass read, without projects deleted meanwhile. A project that couldn't be read keeps its
    /// `last` rows and their snapshot metadata; with none it stays unlisted, which `applyCatalog` takes as unknown.
    nonisolated static func catalog(projects: AnnexJSON, read: AgentsRead, keeping last: AnnexJSON?, quickAgents: AnnexJSON?) -> AnnexJSON {
        var projects = projects, agents = read.agents, meta: [String: AnnexJSON] = [:]
        if !read.missing.isEmpty, case .array(let values) = projects {
            projects = .array(values.filter { !read.missing.contains($0["id"]?.string ?? "") })
        }
        for id in read.failed {
            guard let rows = last?["agents"]?[id] else { continue }
            agents[id] = rows
            for row in Optional(rows).arrayValue {
                if let agentID = row["id"]?.string, let entry = last?["agentsMeta"]?[agentID] { meta[agentID] = entry }
            }
        }
        var catalog: [String: AnnexJSON] = ["projects": projects, "agents": .object(agents), "quickAgents": quickAgents ?? .object([:])]
        if !meta.isEmpty { catalog["agentsMeta"] = .object(meta) }
        return .object(catalog)
    }

    private func beginSynchronizing(hostID: String) {
        hosts[hostID]?.connection = .synchronizing
        hosts[hostID]?.historyReadable = false
        historyReadTokens[hostID] = UUID()
        // Every caller refreshes under the new synchronizing period.
        cancelCatalogRetry(hostID: hostID)
    }

    private func applyDispatcherPresence(_ value: AnnexJSON?, hostID: String) {
        // The socket's first snapshot can beat the REST capability refresh. This is read-only data.
        guard !knownCapabilities.contains(hostID) || capabilities[hostID] != nil else { return }
        let presence = value.flatMap { try? $0.decode(CompanionDispatcherPresence.self) }
        hosts[hostID]?.dispatcherPresence = presence
        applyReportedLastSeen(presence)
    }

    private func applyProjectLinks(_ payload: AnnexJSON, hostID: String) {
        guard payload["projectLinks"] != nil else {
            hosts[hostID]?.projectLinks = nil
            hosts[hostID]?.projectLinksError = nil
            return
        }
        do {
            hosts[hostID]?.projectLinks = try payload.decode(AnnexProjectLinks.self)
            hosts[hostID]?.projectLinksError = nil
        } catch {
            hosts[hostID]?.projectLinks = nil
            hosts[hostID]?.projectLinksError = "The computer sent project links this device cannot read. Projects are shown separately."
        }
    }

    private func applyAppUpdate(_ value: AnnexJSON?, hostID: String, isEvent: Bool = false) {
        hosts[hostID]?.appUpdateRevision = UUID()
        if isEvent { hosts[hostID]?.appUpdateEventRevision = UUID() }
        guard let value else { hosts[hostID]?.appUpdate = nil; return }
        do {
            let update = try value.decode(AnnexAppUpdate.self)
            hosts[hostID]?.appUpdate = update
            hosts[hostID]?.appUpdateError = nil
            if let request = update.request, request.state == .restarting || request.state == .waitingForIdle {
                requestedUpdateVersions[hostID] = request.version
            } else if update.request?.state == .failed || update.request?.state == .cancelled {
                requestedUpdateVersions[hostID] = nil
            }
            reconcileUpdateOutcome(hostID: hostID)
        } catch {
            hosts[hostID]?.appUpdate = nil
            hosts[hostID]?.appUpdateError = "The computer sent update status this device cannot read. Reconnect to refresh it."
        }
    }
    private func reconcileUpdateOutcome(hostID: String) {
        guard updateEpochChanged.contains(hostID), let update = hosts[hostID]?.appUpdate, update.request == nil else { return }
        updateEpochChanged.remove(hostID)
        guard let requested = requestedUpdateVersions.removeValue(forKey: hostID) else { return }
        hosts[hostID]?.appUpdateOutcome = update.currentVersion == requested
            ? "Updated to \(update.currentVersion)."
            : "The computer is running \(update.currentVersion). Update to \(requested) is unconfirmed. Nothing will be retried automatically."
    }

    /// One agent's live state, from the desktop's bulk `agentState` read.
    struct LiveState: Equatable {
        var status: String?
        var sessionState: String?
        var pendingPermission = false
        var pendingQuestion = false
    }

    /// After a reconnect, re-reads what each agent with a cached chat projection is doing now and reconciles,
    /// so one that slept, finished a turn or had its request answered while the phone was away stops showing
    /// the old state. Open conversations also reload their history, as before.
    private func catchUp(hostID: String, transport: any AnnexTransporting) async throws -> AnnexJSON? {
        // A lifecycle event can change the status or end the session without advancing its chat sequence.
        let seen = projections.filter { $0.key.hostID == hostID }.mapValues(CompanionChatBase.Mark.init)
        let token = projectionOrder[hostID]?.token
        let revision = projectionOrder[hostID]?.snapshotRevision
        guard !seen.isEmpty else { return nil }
        var states: [String: LiveState] = [:]
        _ = try requireControl(hostID)
        let rawState = try await transport.read(.agentState)
        try Task.checkCancellation()
        for value in rawState["agents"].arrayValue {
            guard let id = value["agentId"]?.string else { continue }
            states[id] = .init(status: value["status"]?.string, sessionState: value["sessionState"]?.string,
                               pendingPermission: value["pendingPermission"].boolValue == true, pendingQuestion: value["pendingQuestion"].boolValue == true)
        }
        guard projectionOrder[hostID]?.token == token, projectionOrder[hostID]?.snapshotRevision == revision else {
            fullRefreshRequested.insert(hostID)
            refreshAgain.insert(hostID)
            throw CancellationError()
        }
        for (target, mark) in seen {
            guard let state = states[target.agentID], var projection = projections[target],
                  mark == CompanionChatBase.Mark(projection) else { continue }
            let before = projection
            Self.reconcile(&projection, with: state)
            guard projection.status != before.status || projection.capabilities != before.capabilities else { continue }
            projections[target] = projection
            updateAgent(target, projection: projection)
        }
        return rawState
    }

    /// A status event's status on an open chat. A turn that's over keeps no start time.
    private func applyStatus(_ status: CompanionAgentStatus, to target: CompanionTarget, pendingInteraction: Bool) {
        guard !pendingInteraction || (status != .working && status != .idle) else { return }
        projections[target]?.status = status
        if status != .working && status != .approval && status != .waiting { projections[target]?.turnStartedAt = nil }
    }

    private func refreshWakePermission(for target: CompanionTarget) async {
        let detailedStart = CompanionDetailedPerformance.begin(); CompanionDetailedPerformance.refresh(.wakePermission, .started)
        defer { CompanionDetailedPerformance.refresh(.wakePermission, .completed, since: detailedStart) }
        guard !isSuspended, let generation = eventGenerations[target.hostID], let transport = transports[target.hostID],
              let agent = hosts[target.hostID]?.agent(for: target), !agent.isQuick,
              let previous = projections[target], !previous.isAwake else { return }
        guard let snapshot = try? await transport.read(.chatHistory(agentID: target.agentID, sessionID: nil, beforeSeq: nil, limit: 1)),
              snapshot["readOnly"].boolValue == true || snapshot["sessionId"] == .null,
              !isSuspended, eventGenerations[target.hostID] == generation,
              hosts[target.hostID]?.agent(for: target) != nil,
              var projection = projections[target], !projection.isAwake, projection.sessionID == previous.sessionID else { return }
        readOnly.insert(target)
        projection.capabilities = snapshot["canStart"].boolValue && capabilities[target.hostID]?.commands.contains("agent.start") == true
            ? [.chat, .wake] : []
        projections[target] = projection
        updateAgent(target, projection: projection)
        emitHosts()
    }

    /// The desktop's live state wins over the projection's last status. Without a live chat session the agent is
    /// asleep or finished (its chat's own stopped or failed end is kept); one running outside chat keeps its status.
    static func reconcile(_ projection: inout CompanionChatProjector, with state: LiveState) {
        guard let sessionState = state.sessionState else {
            let lifecycle = CompanionChatProjector.status(state.status)
            if projection.isAwake, [.sleeping, .completed, .failed, .stopped].contains(lifecycle) { projection.endSession(lifecycle) }
            return
        }
        // A session that started while the phone was away takes its status here; its own events reset the rest.
        let status: CompanionAgentStatus = state.pendingQuestion ? .waiting : state.pendingPermission ? .approval : CompanionChatProjector.status(sessionState)
        if status == .sleeping { projection.endSession(.sleeping); return }
        projection.status = status
        if status != .working { projection.turnStartedAt = nil }
    }

    private func rememberQuick(_ payload: AnnexJSON, hostID: String) {
        guard payload["kind"]?.string == "quick", let projectID = payload["projectId"]?.string, let agentID = payload["id"]?.string else { return }
        var projects: [String: AnnexJSON] = [:]
        if case .object(let existing) = quickCatalog[hostID] { projects = existing }
        var agents = projects[projectID].arrayValue
        agents.removeAll { $0["id"]?.string == agentID }
        agents.append(payload)
        projects[projectID] = .array(agents)
        quickCatalog[hostID] = .object(projects)
    }

    /// A quick agent's exit, kept on its catalog entry: the desktop drops the agent a minute later, and catalog
    /// refreshes between snapshots reuse these entries.
    private func rememberExit(_ payload: AnnexJSON, hostID: String) {
        guard payload["kind"]?.string == "quick", let agentID = payload["id"]?.string else { return }
        // The exit is newer than any status patch a catalog read in flight would re-apply, and ends any detailed status.
        catalogPatches[hostID]?.forgetStatus(agentID: agentID)
        var fields: [String: AnnexJSON] = ["status": payload["status"] ?? .string("completed"), "detailedStatus": payload["detailedStatus"] ?? .null]
        if let code = payload["exitCode"] { fields["exitCode"] = code }
        if let quick = quickCatalog[hostID], let patched = Self.patching(projectLists: quick, agentID: agentID, fields: fields) {
            quickCatalog[hostID] = patched.value
        }
        if let catalog = lastCatalog[hostID] {
            var cleared = catalog
            if case .object(var object) = cleared, case .object(var meta)? = object["agentsMeta"], case .object(var entry)? = meta[agentID] {
                entry.removeValue(forKey: "detailedStatus")
                meta[agentID] = .object(entry); object["agentsMeta"] = .object(meta); cleared = .object(object)
            }
            lastCatalog[hostID] = Self.patching(cleared, agentID: agentID, fields: fields) ?? cleared
            // Show the exit now, as a status event shows; a refresh may be held behind a read.
            scheduleCatalogRebuild(hostID: hostID)
        }
    }

    @discardableResult private func applyCatalog(_ payload: AnnexJSON, hostID: String) -> Bool {
        let detailedStart = CompanionDetailedPerformance.begin(); defer { CompanionDetailedPerformance.work(.catalogRebuild, since: detailedStart) }
        let performanceStart = CompanionPerformance.begin(); defer { AnnexPerformanceIngress.shared.catalogRebuilt(nanoseconds: CompanionPerformance.synchronousActivity(.snapshotApply, since: performanceStart)) }
        guard var host = hosts[hostID] else { return false }
        var cached: [String: AnnexJSON] = [:]
        for key in ["projects", "agents", "quickAgents", "agentsMeta"] { if let value = payload[key] { cached[key] = value } }
        lastCatalog[hostID] = .object(cached)
        var projects: [CompanionProject] = []
        let previousProjects = Dictionary(host.projects.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let projectIcons = iconCatalog[hostID]?.projects
        let agentIcons = iconCatalog[hostID]?.agents
        // Only a complete, well-formed catalog can establish absence. Snapshots may arrive before
        // all fields do; a missing map or project entry is unknown, whereas an explicit [] is empty.
        let complete: Bool
        if case .array(let values)? = payload["projects"], case .object? = payload["agents"] {
            complete = values.allSatisfy { project in
                guard let id = project["id"]?.string, !id.isEmpty,
                      case .array(let agents)? = payload["agents"]?[id] else { return false }
                return agents.allSatisfy { $0["id"]?.string?.isEmpty == false }
            }
        } else { complete = false }
        for project in payload["projects"].arrayValue {
            guard let projectID = project["id"]?.string, !projectID.isEmpty else { continue }
            let durableValues: [AnnexJSON] = (payload["agents"]?[projectID]).arrayValue
            let quickValues: [AnnexJSON] = (payload["quickAgents"]?[projectID] ?? quickCatalog[hostID]?[projectID]).arrayValue
            var agents: [CompanionAgent] = []
            for (index, value) in (durableValues + quickValues).enumerated() {
                guard let id = value["id"]?.string, !id.isEmpty else { continue }
                let isQuick = value["kind"]?.string.map { $0 == "quick" } ?? (index >= durableValues.count)
                agents.append(catalogAgent(value, target: .init(hostID: hostID, projectID: projectID, agentID: id), isQuick: isQuick,
                                           meta: payload["agentsMeta"]?[id], icon: agentIcons?[id]))
            }
            if !complete {
                let incoming = Set(agents.map(\.id))
                agents += previousProjects[projectID]?.agents.filter { !incoming.contains($0.id) } ?? []
            }
            projects.append(Self.project(project, id: projectID, agents: agents, icon: projectIcons?[projectID]))
        }
        if !complete {
            let incoming = Set(projects.map(\.id))
            projects += host.projects.filter { !incoming.contains($0.id) }
        }
        host.projects = projects
        if complete, !partialCatalogs.contains(hostID) { host.hasLoadedCatalog = true }
        host.dispatcher = dispatcherState(hostID: hostID, icons: agentIcons, meta: payload["agentsMeta"])
        if case .object(let orchestrators)? = payload["orchestrators"] {
            host.providers = orchestrators.map { id, value in
                CompanionProvider(id: id, name: CompanionProviderIdentity.label(id, reported: value["displayName"]?.string ?? value["shortName"]?.string))
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        hosts[hostID] = host
        return complete
    }
    /// One catalog entry as an agent, with what its chat projection knows on top.
    private func catalogAgent(_ value: AnnexJSON, target: CompanionTarget, isQuick: Bool, meta: AnnexJSON?, icon: CompanionIconReference?) -> CompanionAgent {
        let id = target.agentID
        // A durable agent that slept while the phone was away: the desktop drops chat events from its
        // replay when the agent exits, and a reconnect resumes from the snapshot's seq anyway, so the
        // session's end never arrives. The catalog's "sleeping" is newer than the projection's last state.
        if value["kind"]?.string != "quick", value["status"]?.string == "sleeping", projections[target]?.isAwake == true {
            projections[target]?.endSession(.sleeping)
        }
        let projection = projections[target]
        let name: String = value["name"]?.string ?? id
        let mission: String? = value["mission"]?.string ?? value["prompt"]?.string
        let subtitle: String = isQuick && (mission?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            ? "Started on computer" : mission ?? value["branch"]?.string ?? ""
        let detailed = value["detailedStatus"] ?? meta?["detailedStatus"]
        // Without a live chat session the chat snapshot can only say "sleeping". When the catalog says
        // the agent is running anyway (in a terminal or headless), the catalog is right.
        let runsOutsideChat = readOnly.contains(target) && value["status"]?.string == "running"
        let status: CompanionAgentStatus = (runsOutsideChat ? nil : projection?.status)
            ?? CompanionChatProjector.status(value["status"]?.string, detailed: detailed)
        let model: String? = projection?.model ?? value["model"]?.string
        let supported = availableCapabilities(projection?.capabilities ?? [], target: target)
        let activity = (value["lastActivityAt"] ?? value["spawnedAt"]).flatMap(Self.date(from:))
        var agent = CompanionAgent(id: target, name: name, subtitle: subtitle, status: status, model: model, capabilities: supported,
                                   executionMode: value["executionMode"]?.string ?? meta?["executionMode"]?.string, lastActivity: activity,
                                   isQuick: isQuick, hasExited: isQuick && Self.exitedStatuses.contains(value["status"]?.string ?? ""),
                                   exitCode: value["exitCode"]?.integer.map(Int.init),
                                   turnStartedAt: projection?.turnStartedAt, contextUsage: projection?.contextUsage)
        Self.applyIdentity(value, icon: icon, to: &agent)
        if !isQuick { agent.savedModel = value["model"]?.string }
        Self.applyLifecycle(value["status"]?.string, detailed: detailed, to: &agent)
        if case .bool(let has)? = value["hasSession"] { agent.hasSession = has }
        agent.branch = value["branch"]?.string
        agent.orchestrator = value["orchestrator"]?.string
        agent.sessionHistory = (value["sessionHistory"] ?? meta?["sessionHistory"])?.string.flatMap(CompanionSessionHistorySupport.init(rawValue:))
        agent.routing = capabilities[target.hostID]?.supportsHelperRouting == true ? CompanionHelperRoutingDecision(json: value["routing"]) : nil
        if !isQuick { agent.parentAgentID = value["parentAgentId"]?.string }
        agent.session = projection.map(\.session)
        agent.chatControls = projection.flatMap { chatControls($0, target: target) }
        agent.slashCommands = projection.flatMap { slashCommands($0, target: target) }
        return agent
    }
    /// A project's name and identity. The desktop's `displayName` overrides its `name`.
    nonisolated static func project(_ value: AnnexJSON, id: String, agents: [CompanionAgent], icon: CompanionIconReference?) -> CompanionProject {
        CompanionProject(id: id, name: value["displayName"]?.string ?? value["name"]?.string ?? id, agents: agents,
                         color: value["color"]?.string, emoji: value["emoji"]?.string,
                         icon: icon, path: value["path"]?.string)
    }
    /// An agent's identity, saved Access and orchestration policy from its catalog entry.
    nonisolated static func applyIdentity(_ value: AnnexJSON, icon: CompanionIconReference?, to agent: inout CompanionAgent) {
        agent.color = value["color"]?.string
        agent.emoji = value["emoji"]?.string
        agent.icon = icon
        agent.access = value["access"]?.string.flatMap(CompanionPermissionLevel.init(rawValue:))
        agent.orchestration = CompanionOrchestration(json: value["orchestration"])
    }
    /// The desktop's `detailedStatus`, or nil when it sends none.
    /// The desktop lifecycle fields a catalog row and an `agent:status` event both carry, applied the same way.
    nonisolated static func applyLifecycle(_ status: String?, detailed: AnnexJSON?, to agent: inout CompanionAgent) {
        if !agent.isQuick {
            switch status {
            case "sleeping": agent.isSleepingOnDesktop = true
            case "running", "waking", "spawning", "starting", "stopping": agent.isSleepingOnDesktop = false
            default: agent.isSleepingOnDesktop = nil
            }
        }
        agent.detail = detail(from: detailed)
    }
    nonisolated static func detail(from value: AnnexJSON?) -> CompanionAgentDetail? {
        guard let value, case .object = value else { return nil }
        return .init(state: value["state"]?.string, message: value["message"]?.string, toolName: value["toolName"]?.string,
                     since: value["timestamp"].flatMap(date(from:)))
    }
    /// A tracked quick agent's status once its process has exited (`trackedQuickAgents` in `annex-server.ts`).
    nonisolated static let exitedStatuses: Set<String> = ["completed", "failed", "cancelled"]
    /// Desktop timestamps are milliseconds since 1970, or ISO 8601 strings. Zero means unknown.
    nonisolated static func date(from value: AnnexJSON) -> Date? {
        CompanionTimestamp.date(from: value)
    }
    private func target(agentID: String, hostID: String) -> CompanionTarget? {
        hosts[hostID]?.allAgents.first { $0.id.agentID == agentID }?.id
    }
    private func project(_ event: AnnexJSON, target: CompanionTarget, hostSequence: Int64? = nil, alreadyAdmitted: Bool = false, performanceReceipt: AnnexPerformanceReceipt? = nil) {
        let detailedStart = CompanionDetailedPerformance.begin(); defer { CompanionDetailedPerformance.measuredProjection(since: detailedStart, target: target, receipt: performanceReceipt?.ordinal) }
        let performanceStart = CompanionPerformance.begin(); defer { CompanionPerformance.end(.wireProjection, target: target, since: performanceStart) }
        CompanionPerformance.incoming(target: target, kind: .init(wireKind: event["type"]?.string))
        if !alreadyAdmitted {
            guard projectionOrder[target.hostID, default: .init()].admitChat(event, target: target, projectedSession: projections[target]?.sessionID, hostSequence: hostSequence) else { return }
        }
        // Live events leave the saved transcript era, even when the session id is unchanged.
        projections[target, default: .init()].allowsHistoricalQueueInference = false
        let oldSession = projections[target]?.sessionID
        let oldSequence = projections[target]?.lastSequence ?? 0
        AnnexTelemetry.shared.measurePerformance(.projectorApply, messageCount: projections[target]?.items.count ?? 0) {
            projections[target, default: .init()].apply(event)
        }
        guard let projection = projections[target], projection.sessionID != oldSession || projection.lastSequence > oldSequence else { return }
        // A live session started after a read-only snapshot, as when history loads before a new agent's chat is up.
        // Its start (with the capabilities) may have arrived before the agent was listed, so re-read the snapshot.
        if let session = projection.sessionID, session != oldSession, readOnly.remove(target) != nil {
            Task { _ = try? await history(for: target) }
        }
        let changed = updateAgent(target, projection: projection)
        CompanionDetailedPerformance.expectApplication(performanceReceipt?.ordinal)
        emit(projection.liveUpdate(for: event, target: target, previousSessionID: oldSession).recordingPerformance(performanceReceipt))
        if changed { emitHosts() }
    }
    /// The agent a status event names; some desktop status events say `agentId`.
    nonisolated static func statusAgentID(_ payload: AnnexJSON) -> String? { payload["id"]?.string ?? payload["agentId"]?.string }
    /// A `running` status with no detailed status (`onAgentDisplayState`): only that the process is awake.
    nonisolated static func isAwakeSignal(_ payload: AnnexJSON) -> Bool {
        if case .object? = payload["detailedStatus"] { return false }
        return payload["status"]?.string == "running"
    }
    /// The lifecycle fields a status event carries, as a catalog row names them.
    nonisolated static let statusFields = ["status", "detailedStatus", "lastActivityAt"]

    /// Whether a status change moves the agent between lifecycle phases. Running and idle are one phase (awake);
    /// every other raw status, and none, is its own: sleeping, waking, error, creating. Crossing between phases
    /// changes row fields only a catalog read carries (`executionMode`, null until running; `hasSession`), so it
    /// refreshes at once. Running and idle back and forth, and detail changes, keep the safety cadence.
    nonisolated static func crossesLifecycle(from previous: String?, to next: String?) -> Bool {
        guard let next else { return false }
        func phase(_ status: String?) -> String? { status == "running" || status == "idle" ? "awake" : status }
        return phase(previous) != phase(next)
    }
    /// The raw status the cached catalog row (or the Dispatcher's record) holds for an agent.
    private func cachedStatus(agentID: String, hostID: String) -> String? {
        if case .object(let dispatcher)? = dispatcherCatalog[hostID], dispatcher["agent"]?["id"]?.string == agentID {
            return dispatcher["agent"]?["status"]?.string
        }
        let lists = [lastCatalog[hostID]?["agents"], lastCatalog[hostID]?["quickAgents"], quickCatalog[hostID]]
        for case .object(let projects)? in lists {
            for case .array(let rows) in projects.values {
                if let row = rows.first(where: { $0["id"]?.string == agentID }) { return row["status"]?.string }
            }
        }
        return nil
    }

    /// Patches a status event's fields onto the agent's cached catalog row (or the Dispatcher's record) and re-applies
    /// the cached catalog. Returns the matched project IDs (empty set for Dispatcher-only), or nil when no cached row matched.
    private func patchCatalogStatus(_ payload: AnnexJSON, hostID: String) -> Set<String>? {
        guard let agentID = Self.statusAgentID(payload) else { return nil }
        var fields: [String: AnnexJSON] = [:]
        for key in Self.statusFields { if let value = payload[key] { fields[key] = value } }
        // An event without a detailed status has none, as a catalog row without one does; don't keep the old one.
        if payload["detailedStatus"] == nil { fields["detailedStatus"] = .null }
        catalogPatchSequence += 1
        catalogPatches[hostID, default: .init()].note(status: fields, agentID: agentID, sequence: catalogPatchSequence)
        if let quick = quickCatalog[hostID] { quickCatalog[hostID] = Self.patching(projectLists: quick, agentID: agentID, fields: fields)?.value ?? quick }
        let isDispatcher = dispatcherCatalog[hostID]?["agent"]?["id"]?.string == agentID
        guard var catalog = lastCatalog[hostID] else { return nil }
        // A snapshot's per-agent meta would otherwise put back the detailed status this event cleared.
        catalog = CompanionProgressiveSnapshot.patchingMeta(catalog, agentID: agentID, status: fields)
        lastCatalog[hostID] = catalog
        let patched = Self.patchingDetailed(catalog, agentID: agentID, fields: fields)
        if let patched { lastCatalog[hostID] = patched.value }
        guard patched != nil || isDispatcher else { return nil }
        scheduleCatalogRebuild(hostID: hostID)
        return patched?.projectIDs ?? []
    }

    /// One re-apply for a burst of patches that arrive together.
    private func scheduleCatalogRebuild(hostID: String) {
        guard pendingCatalogRebuilds.insert(hostID).inserted else { return }
        Task { [weak self] in
            await Task.yield()
            guard let self, self.pendingCatalogRebuilds.remove(hostID) != nil, let catalog = self.lastCatalog[hostID] else { return }
            self.applyCatalog(catalog, hostID: hostID)
            self.emitHosts()
        }
    }

    /// A catalog with one agent's fields replaced in its `agents` and `quickAgents` project lists; nil when no row matches.
    nonisolated static func patching(_ catalog: AnnexJSON, agentID: String, fields: [String: AnnexJSON]) -> AnnexJSON? {
        patchingDetailed(catalog, agentID: agentID, fields: fields)?.value
    }
    nonisolated static func patchingDetailed(_ catalog: AnnexJSON, agentID: String, fields: [String: AnnexJSON]) -> (value: AnnexJSON, projectIDs: Set<String>)? {
        guard case .object(var object) = catalog else { return nil }
        var matchedProjects: Set<String> = []
        var found = false
        for key in ["agents", "quickAgents"] {
            guard let lists = object[key], let result = patching(projectLists: lists, agentID: agentID, fields: fields) else { continue }
            object[key] = result.value
            matchedProjects.formUnion(result.projectIDs)
            found = true
        }
        return found ? (.object(object), matchedProjects) : nil
    }
    nonisolated static func patching(projectLists: AnnexJSON, agentID: String, fields: [String: AnnexJSON]) -> (value: AnnexJSON, projectIDs: Set<String>)? {
        guard case .object(var projects) = projectLists else { return nil }
        var matchedProjects: Set<String> = []
        for (projectID, list) in projects {
            guard case .array(var rows) = list else { continue }
            var projectMatched = false
            for index in rows.indices {
                guard case .object(var row) = rows[index], row["id"]?.string == agentID else { continue }
                for (key, value) in fields { row[key] = value == .null ? nil : value }
                rows[index] = .object(row); projectMatched = true
            }
            if projectMatched {
                projects[projectID] = .array(rows)
                matchedProjects.insert(projectID)
            }
        }
        return matchedProjects.isEmpty ? nil : (.object(projects), matchedProjects)
    }

    @discardableResult private func updateAgent(_ target: CompanionTarget, projection: CompanionChatProjector) -> Bool {
        guard var agent = hosts[target.hostID]?.agent(for: target) else { return false }
        let previous = agent
        // An agent running outside chat (it has an execution mode but no live chat) keeps its catalog status.
        let runsOutsideChat = readOnly.contains(target) && agent.executionMode != nil
        if !runsOutsideChat { agent.status = projection.status }
        agent.capabilities = availableCapabilities(projection.capabilities, target: target)
        if let model = projection.model { agent.model = model }
        agent.turnStartedAt = projection.turnStartedAt
        agent.contextUsage = projection.contextUsage
        agent.session = projection.session
        agent.chatControls = chatControls(projection, target: target)
        agent.slashCommands = slashCommands(projection, target: target)
        guard agent != previous else { return false }
        if hosts[target.hostID]?.dispatcher?.agent?.id == target { hosts[target.hostID]?.dispatcher?.agent = agent; return true }
        guard let projectIndex = hosts[target.hostID]?.projects.firstIndex(where: { $0.id == target.projectID }),
              let agentIndex = hosts[target.hostID]?.projects[projectIndex].agents.firstIndex(where: { $0.id == target }) else { return false }
        hosts[target.hostID]?.projects[projectIndex].agents[agentIndex] = agent
        return true
    }

    // MARK: Dispatcher (`dispatcher` v1)


    func sleepAgent(_ target: CompanionTarget, clientCommandID: String) async throws {
        guard capabilities[target.hostID]?.commands.contains("agent.stop") == true,
              let agent = hosts[target.hostID]?.agent(for: target), !agent.isQuick,
              agent.isSleepingOnDesktop == false else {
            throw CompanionServiceError.rejected("Refresh the agent's status before putting it to sleep.")
        }
        _ = try await execute(.stop(agentID: target.agentID), id: clientCommandID, hostID: target.hostID)
    }

    func refreshSleepState(_ target: CompanionTarget) async throws {
        await refresh(hostID: target.hostID, forceCatalogRead: true)
        guard hosts[target.hostID]?.connection.canOperate == true else {
            throw CompanionServiceError.unavailable("Reconnect to the computer to confirm whether the agent is asleep.")
        }
    }

    // MARK: Provider v2 (explicit opt-in, no uncertain-command redispatch)

    private func providerV2Context(_ target: CompanionTarget, starting: Bool = false) throws -> (AnnexCapabilities, UUID) {
        guard !isSuspended, hosts[target.hostID]?.connection.canOperate == true,
              let caps = capabilities[target.hostID], caps.version == 1, caps.controlAuth == "mtls-pinned-client",
              caps.controlAvailable == true, caps.supportsProviderApplyV2,
              !starting || caps.supportsProviderStartV2,
              let agent = hosts[target.hostID]?.agent(for: target),
              !agent.isQuick, agent.isSleepingOnDesktop == true, let generation = reviewGenerations[target.hostID] else {
            throw CompanionServiceError.unavailable("Reconnect to a computer that offers this checked provider action, and confirm the agent is asleep. Unsupported v2 never falls back to a generic update or v1 command.")
        }
        return (caps, generation)
    }
    /// Never called to reconcile an old command. The target lock survives disconnect/epoch changes.
    private func providerV2Receipt(_ kind: AnnexCommand.Kind, target: CompanionTarget, epoch: String,
                                   clientCommandID: String) async throws -> AnnexCommandReceipt {
        let key = CompanionCommandKey(hostID: target.hostID, commandID: clientCommandID)
        guard providerV2Unresolved.contains(target) == false, !providerV2Attempted.contains(key) else {
            throw CompanionServiceError.uncertain("The previous provider action is unresolved. It will not be sent again. Review the computer before another Apply or Start.")
        }
        providerV2Attempted.insert(key); providerV2Unresolved.insert(target)
        let command = AnnexCommand(commandID: clientCommandID, epoch: epoch, kind: kind)
        do {
            let receipt = try await transport(for: target.hostID).execute(command)
            guard receipt.version == 1, receipt.commandId == clientCommandID, receipt.epoch == epoch,
                  wrongMachineError(receipt, command: command, hostID: target.hostID) == nil else {
                throw CompanionServiceError.uncertain("The computer's provider receipt did not match this command and target. Its outcome stays unknown.")
            }
            return receipt
        } catch {
            // No retry API, transport recreation or TTL can authorize a second mutation.
            throw CompanionServiceError.uncertain("The provider action's reply could not be verified. Its outcome stays unknown. This app will not send it again; check the computer.")
        }
    }
    func providerV2WitnessIsCurrent(_ witness: CompanionProviderV2Preview, starting: Bool) -> Bool {
        guard let (caps, generation) = try? providerV2Context(witness.target, starting: starting) else { return false }
        return witness.epoch == caps.epoch && witness.generation == generation
            && caps.providerControlV2 == witness.capability
            && providerV2CapabilityRevisions[witness.target.hostID] == witness.capabilityRevision
    }
    func providerPreviewV2(_ target: CompanionTarget, provider: String) async throws -> CompanionProviderV2Preview {
        let (caps, generation) = try providerV2Context(target)
        guard let capabilityRevision = providerV2CapabilityRevisions[target.hostID] else {
            throw CompanionServiceError.unavailable("Refresh this computer's provider capabilities before previewing.")
        }
        let command = AnnexCommand(epoch: caps.epoch, kind: .providerPreviewV2(agentID: target.agentID, provider: provider, selection: .init()))
        let receipt = try await transport(for: target.hostID).execute(command)
        let (current, currentGeneration) = try providerV2Context(target)
        guard current.epoch == caps.epoch, currentGeneration == generation,
              providerV2CapabilityRevisions[target.hostID] == capabilityRevision,
              receipt.version == 1, receipt.commandId == command.commandID, receipt.epoch == command.epoch,
              wrongMachineError(receipt, command: command, hostID: target.hostID) == nil else {
            throw CompanionServiceError.unavailable("The connection or target changed during this preview. Refresh before applying.")
        }
        guard receipt.status == .completed, let result = receipt.result else {
            throw CompanionServiceError.rejected(CompanionProviderReason.message(receipt.error?.code))
        }
        let value = try decodeProvider(AnnexProviderPreviewV2.self, result: result)
        guard value.matches(agent: target.agentID, provider: provider, selection: .init()), let capability = current.providerControlV2 else {
            throw CompanionServiceError.unavailable("The computer returned a different provider intent. Nothing can be applied from this preview.")
        }
        return .init(value: value, target: target, epoch: caps.epoch, generation: generation, capabilityRevision: capabilityRevision, capability: capability)
    }
    func applyProviderV2(_ target: CompanionTarget, preview: CompanionProviderV2Preview,
                         clientCommandID: String) async throws -> CompanionProviderV2ApplyOutcome {
        let (caps, generation) = try providerV2Context(target)
        guard preview.target == target, preview.epoch == caps.epoch, preview.generation == generation,
              providerV2CapabilityRevisions[target.hostID] == preview.capabilityRevision,
              preview.value.matches(agent: target.agentID, provider: preview.value.contract.proposed.provider, selection: .init()),
              let capability = caps.providerControlV2, preview.value.permitsApply(capability: capability) else {
            throw CompanionServiceError.unavailable("Refresh and review this provider proposal before Apply. Nothing was sent.")
        }
        let kind = AnnexCommand.Kind.providerChangeV2(agentID: target.agentID, provider: preview.value.contract.proposed.provider,
                                                    selection: .init(), expectedState: preview.value.preview.expectedState)
        let receipt = try await providerV2Receipt(kind, target: target, epoch: caps.epoch, clientCommandID: clientCommandID)
        if receipt.status == .rejected, receipt.result == nil, receipt.transition == nil, receipt.contract == nil {
            providerV2Unresolved.remove(target)
            return .refused(CompanionProviderReason.message(receipt.error?.code))
        }
        if receipt.status == .failed, let transition = try receipt.providerTransitionV2,
           transition.isAcknowledgedConflict, transition.target?.agentId == target.agentID,
           transition.proposed == preview.value.contract.proposed {
            // Acknowledged differing write, not a successful Apply or proof of no effects.
            return .conflict(transition)
        }
        guard receipt.status == .completed, let result = receipt.result else {
            throw CompanionServiceError.uncertain("The computer did not confirm this Apply. It may have written settings. Check the computer before another action.")
        }
        let value = try decodeProvider(AnnexProviderApplyReceiptV2.self, result: result)
        guard value.matches(preview.value), value.outcome.historyRetained, !value.outcome.contextTransferred,
              value.outcome.settingsReset == preview.value.preview.outcome.settingsReset,
              value.outcome.instructions == preview.value.preview.outcome.instructions else {
            throw CompanionServiceError.uncertain("The Apply receipt did not match the reviewed saved intent. No Start is authorized; check the computer.")
        }
        let applied = CompanionProviderV2Applied(value: value, target: target, epoch: caps.epoch, commandID: clientCommandID)
        providerV2Applied[target] = applied; providerV2Unresolved.remove(target)
        return .saved(applied)
    }
    func startProviderV2(_ target: CompanionTarget, applied: CompanionProviderV2Applied, witness: CompanionProviderV2Preview,
                         clientCommandID: String) async throws -> CompanionProviderV2StartOutcome {
        let (caps, generation) = try providerV2Context(target, starting: true)
        guard providerV2Applied[target] == applied, applied.target == target, applied.epoch == caps.epoch,
              witness.target == target, witness.epoch == caps.epoch, witness.generation == generation,
              providerV2CapabilityRevisions[target.hostID] == witness.capabilityRevision, let token = applied.value.nextWake?.readyToken,
              witness.value.matches(agent: target.agentID, provider: applied.value.contract.saved.provider, selection: .init()),
              witness.value.preview.expectedState == token, witness.value.contract.saved == applied.value.contract.saved,
              witness.value.contract.proposed == applied.value.contract.saved,
              let capability = caps.providerControlV2, witness.value.permitsApply(capability: capability) else {
            throw CompanionServiceError.unavailable("Start requires the original Apply receipt and a fresh matching state witness on this connection. Nothing was sent.")
        }
        let expected = applied.value.contract.saved
        let receipt = try await providerV2Receipt(.providerStartV2(agentID: target.agentID, expected: expected, expectedState: token),
                                                 target: target, epoch: caps.epoch, clientCommandID: clientCommandID)
        let raw = receipt.status == .completed ? receipt.result?["contract"] : receipt.contract
        if receipt.status == .rejected, raw == nil, receipt.result == nil, receipt.transition == nil {
            providerV2Unresolved.remove(target); providerV2Applied[target] = nil
            return .refused(CompanionProviderReason.message(receipt.error?.code))
        }
        guard let raw else { throw CompanionServiceError.uncertain("Start outcome unknown. No creation evidence could be verified; check the computer before another Start.") }
        let value = try decodeProvider(AnnexProviderStartReceiptV2.self, result: raw)
        guard value.version == 2, value.target.agentId == target.agentID, value.target.commandId == clientCommandID,
              value.target.hostEpoch == caps.epoch, value.result.configPersistedByStart == false else {
            throw CompanionServiceError.uncertain("Start evidence names a different command or target. Its outcome stays unknown.")
        }
        if receipt.status == .rejected, value.result.status == "refused_before_creation", value.start.state == .notObserved {
            providerV2Unresolved.remove(target); providerV2Applied[target] = nil
            return .refused(CompanionProviderReason.message(receipt.error?.code))
        }
        guard value.matches(agent: target.agentID, command: clientCommandID, epoch: caps.epoch, expected: expected),
              value.start.state == .observed,
              (receipt.status == .completed && value.result.status == "start_acknowledged") ||
                (receipt.status == .failed && value.result.status == "failed_after_creation") else {
            throw CompanionServiceError.uncertain("The Start command's creation is unknown. The app will not issue another Start; check the computer.")
        }
        // A failed command with historical creation is not permission to start again.
        if receipt.status == .completed { providerV2Unresolved.remove(target) }
        providerV2Applied[target] = nil
        return .evidence(value, completed: receipt.status == .completed)
    }

    private func requireConfirmedSleep(_ target: CompanionTarget) throws {
        guard capabilities[target.hostID]?.commands.contains("agent.stop") == true,
              hosts[target.hostID]?.agent(for: target)?.isQuick == false else {
            throw CompanionServiceError.unavailable("This computer does not offer confirmed Sleep for this agent.")
        }
    }
    private func providerResult(_ kind: AnnexCommand.Kind, target: CompanionTarget, id: String) async throws -> AnnexJSON {
        try requireConfirmedSleep(target)
        guard let caps = capabilities[target.hostID] else { throw CompanionServiceError.unavailable("Reconnect to the computer.") }
        let key = CompanionCommandKey(hostID: target.hostID, commandID: id)
        guard !expiredCommandIDs.contains(key) else {
            throw CompanionServiceError.uncertain("The computer restarted. The previous action's outcome is still unknown. Check the agent on the computer before another action.")
        }
        if let previous = savedCommands[key], Date().timeIntervalSince(previous.createdAt) * 1000 >= Double(caps.idempotency.ttlMs) {
            throw CompanionServiceError.uncertain("The computer's retry window expired. The previous action's outcome is still unknown. Check the agent on the computer before another action.")
        }
        let command = savedCommands[key] ?? AnnexCommand(commandID: id, epoch: caps.epoch, kind: kind)
        guard command.epoch == caps.epoch else { throw CompanionServiceError.uncertain("The computer restarted. The previous action's outcome is still unknown. Check the agent on the computer before another action.") }
        savedCommands[key] = command
        let receipt: AnnexCommandReceipt
        do { receipt = try await transport(for: target.hostID).execute(command) }
        catch AnnexTransportError.rejected(let status, let code, _) {
            if status == 409 { throw CompanionServiceError.rejected(CompanionProviderReason.message(code)) }
            // A transport/auth rejection cannot resolve a previously lost command's outcome.
            throw CompanionServiceError.unavailable("The computer refused access to this provider action. Check the connection and computer permissions.")
        }
        catch let error as CompanionServiceError { throw error }
        catch AnnexTransportError.commandNotSent { throw CompanionServiceError.rejected(Self.readableError(AnnexTransportError.commandNotSent)) }
        catch { throw CompanionServiceError.uncertain("The reply was lost. Check the previous result before another provider action.") }
        if let error = wrongMachineError(receipt, command: command, hostID: target.hostID) { throw error }
        switch receipt.status {
        case .rejected: throw CompanionServiceError.rejected(CompanionProviderReason.message(receipt.error?.code))
        case .failed: throw CompanionServiceError.uncertain(CompanionProviderReason.message(receipt.error?.code))
        case .completed:
            guard let result = receipt.result else { throw CompanionServiceError.uncertain("The computer's result could not be verified. Check the previous result before another action.") }
            return result
        }
    }
    private func decodeProvider<T: Decodable>(_ type: T.Type, result: AnnexJSON) throws -> T {
        do { return try JSONDecoder().decode(type, from: JSONEncoder().encode(result)) }
        catch { throw CompanionServiceError.uncertain("The computer's provider result could not be verified. Check the previous result before another action.") }
    }
    func sleepAndWait(_ target: CompanionTarget, clientCommandID: String) async throws {
        let key = CompanionCommandKey(hostID: target.hostID, commandID: clientCommandID)
        if expiredCommandIDs.contains(key) { throw CompanionSleepConfirmationExpired() }
        if let original = savedCommands[key], let caps = capabilities[target.hostID],
           original.epoch != caps.epoch || Date().timeIntervalSince(original.createdAt) * 1000 >= Double(caps.idempotency.ttlMs) {
            throw CompanionSleepConfirmationExpired()
        }
        let result = try await providerResult(.stop(agentID: target.agentID, waitForStopped: true), target: target, id: clientCommandID)
        let stopped = try decodeProvider(AnnexStoppedAcknowledgment.self, result: result)
        guard stopped.agentId == target.agentID, stopped.confirmsSleep else {
            throw CompanionServiceError.uncertain("Sleep was requested, but process exit and saved history are not confirmed yet.")
        }
    }

    func setDispatcher(enabled: Bool, hostID: String, clientCommandID: String) async throws {
        let receipt = try await execute(.setDispatcherEnabled(enabled), id: clientCommandID, hostID: hostID)
        // The receipt says where it ended up; `dispatcher:changed` and a snapshot with its agent follow.
        let result = receipt.result
        applyDispatcherChange(enabled: result?["enabled"]?.boolOrNil ?? enabled,
                              agentID: result?["agentId"]?.string,
                              voiceCallActive: result?["voiceCallActive"]?.boolOrNil,
                              hostID: hostID)
    }
    private func retireRemoteReads(hostID: String) {
        handoffListGenerations = handoffListGenerations.filter { $0.key.hostID != hostID }
        handoffChoices = handoffChoices.filter { $0.key.target.hostID != hostID }
        handoffChoiceGenerations = handoffChoiceGenerations.filter { $0.key.target.hostID != hostID }
        roleReadProofs = roleReadProofs.filter { $0.key.hostID != hostID }
        roleReadGenerations = roleReadGenerations.filter { $0.key.hostID != hostID }
    }

    private func applyGroupProjects(_ value: AnnexJSON?, hostID: String) {
        let previous = hosts[hostID]?.groupProjects
        do {
            guard case .array(let rows)? = value, rows.count <= 1000 else { throw AnnexTransportError.malformedResponse }
            let groups = try rows.map { try CompanionGroupProject(json: $0, hostID: hostID) }
            guard Set(groups.map(\.id)).count == groups.count else { throw AnnexTransportError.malformedResponse }
            hosts[hostID]?.groupProjects = groups; hosts[hostID]?.groupProjectsError = nil
            for target in roleReadGenerations.keys where target.hostID == hostID &&
                previous?.first(where: { $0.id == target.groupID }) != groups.first(where: { $0.id == target.groupID }) {
                roleReadGenerations[target] = nil; roleReadProofs[target] = nil
            }
        } catch {
            hosts[hostID]?.groupProjects = nil
            hosts[hostID]?.groupProjectsError = "Group projects could not be read from this computer."
            roleReadProofs = roleReadProofs.filter { $0.key.hostID != hostID }
            roleReadGenerations = roleReadGenerations.filter { $0.key.hostID != hostID }
        }
    }

    private func requireHandoffActor(_ target: CompanionTarget) throws -> (AnnexCapabilities, UUID, any AnnexTransporting) {
        guard !isSuspended, hosts[target.hostID]?.connection.canOperate == true,
              let caps = capabilities[target.hostID],
              let owner = registeredTransportIDs[target.hostID],
              hosts[target.hostID]?.allAgents.contains(where: { $0.id == target && !$0.isQuick }) == true else {
            throw CompanionServiceError.unavailable("Choose a saved agent on this connected computer to use handoffs.")
        }
        return (caps, owner, try transport(for: target.hostID))
    }

    func managedHooks(_ request: CompanionManagedHookRequest, target: CompanionTarget) async throws -> CompanionManagedHookReply {
        guard !isSuspended, hosts[target.hostID]?.connection.canOperate == true, let owner = registeredTransportIDs[target.hostID] else {
            throw CompanionServiceError.unavailable("Reconnect to this computer to review its hooks.")
        }
        let reply = try await CompanionManagedHooksWire.send(request, target: target, over: try transport(for: target.hostID))
        // A reply from a replaced pairing says nothing about the current one.
        guard registeredTransportIDs[target.hostID] == owner else {
            throw request.isDecision ? CompanionManagedHookError.unconfirmed : .stale
        }
        return reply
    }

    func handoffs(for target: CompanionTarget, cursor: String?) async throws -> CompanionHandoffListRead {
        let generation = UUID()
        handoffListGenerations[target] = generation
        let (caps, owner, transport) = try requireHandoffActor(target)
        do {
            let raw: AnnexJSON, restarted: Bool
            do { raw = try await transport.read(.handoffs(agentID: target.agentID, cursor: cursor, epoch: caps.epoch)); restarted = false }
            catch AnnexTransportError.rejected(409, "handoffs_changed"?, _) where cursor != nil {
                guard handoffListGenerations[target] == generation, registeredTransportIDs[target.hostID] == owner,
                      capabilities[target.hostID]?.epoch == caps.epoch else { throw CompanionServiceError.unavailable("The computer connection changed. Reload handoffs.") }
                raw = try await transport.read(.handoffs(agentID: target.agentID, epoch: caps.epoch)); restarted = true
            }
            guard handoffListGenerations[target] == generation, registeredTransportIDs[target.hostID] == owner,
                  capabilities[target.hostID]?.epoch == caps.epoch else { throw CompanionServiceError.unavailable("The computer connection changed. Reload handoffs.") }
            let page = try CompanionHandoffPage(json: raw, agentID: target.agentID, epoch: caps.epoch)
            let read = CompanionHandoffListRead(target: target, page: page, witness: .init(id: generation, epoch: caps.epoch, transportID: owner, revision: page.revision), restarted: restarted)
            return read
        } catch let error as CompanionServiceError { throw error }
        catch { throw CompanionServiceError.unavailable("Handoffs could not be read. Reload this computer's list.") }
    }

    func handoffTargets(for target: CompanionTarget, responseID: String?) async throws -> CompanionHandoffChoicesRead {
        let key = HandoffChoicesKey(target: target, responseID: responseID), generation = UUID()
        handoffChoiceGenerations[key] = generation; handoffChoices[key] = nil
        let (caps, owner, transport) = try requireHandoffActor(target)
        do {
            let raw = try await transport.read(.handoffTargets(agentID: target.agentID, id: responseID, epoch: caps.epoch))
            guard handoffChoiceGenerations[key] == generation, registeredTransportIDs[target.hostID] == owner,
                  capabilities[target.hostID]?.epoch == caps.epoch else { throw CompanionServiceError.unavailable("The computer connection changed. Reload handoff choices.") }
            let choices = try CompanionHandoffTargets(json: raw, agentID: target.agentID, epoch: caps.epoch, responseID: responseID)
            let read = CompanionHandoffChoicesRead(target: target, responseID: responseID, choices: choices,
                witness: .init(id: generation, epoch: caps.epoch, transportID: owner, revision: choices.revision))
            handoffChoices[key] = read
            return read
        } catch let error as CompanionServiceError { throw error }
        catch { throw CompanionServiceError.unavailable("Handoff choices could not be read. Reload before saving.") }
    }

    func performHandoff(_ intent: AnnexHandoffIntent, target: CompanionTarget, list: CompanionHandoffListRead?, choices: CompanionHandoffChoicesRead?, clientCommandID: String) async throws -> CompanionHandoffToolResult {
        let kind = AnnexCommand.Kind.handoff(agentID: target.agentID, intent: intent)
        let key = CompanionCommandKey(hostID: target.hostID, commandID: clientCommandID)
        if let previous = workflowOperations[key] {
            guard previous.command.kind == kind else { throw CompanionServiceError.rejected("The original handoff request cannot be changed. Check its result first.") }
            return try await checkHandoff(target, clientCommandID: clientCommandID)
        }
        let (caps, owner, _) = try requireHandoffActor(target)
        let scope = WorkflowScope.handoff(target)
        guard !workflowOperations.values.contains(where: { $0.scope == scope && $0.unresolved }) else {
            throw CompanionServiceError.uncertain("Check the original handoff request before saving another one.")
        }
        func availableChoices(_ responseID: String?) throws -> CompanionHandoffTargets {
            let key = HandoffChoicesKey(target: target, responseID: responseID)
            guard let choices, choices.target == target, choices.responseID == responseID,
                  handoffChoices[key]?.witness == choices.witness, choices.witness.epoch == caps.epoch,
                  choices.witness.transportID == owner else { throw CompanionServiceError.rejected("Reload the available handoff choices before saving.") }
            return choices.choices
        }
        func row(_ id: String, direction: CompanionHandoffPage.Row.Direction) throws -> CompanionHandoffPage.Row {
            // The contract keeps participant IDs usable across reads; its revision is a change detector, not authority.
            // The original authenticated host/epoch and native participant/current-state checks still bind this Save.
            guard let list, list.target == target,
                  list.witness.epoch == caps.epoch, list.witness.transportID == owner,
                  let row = list.page.rows.first(where: { $0.id == id && $0.direction == direction }) else {
                throw CompanionServiceError.rejected("Reload and select the original handoff before saving.")
            }
            return row
        }
        switch intent {
        case .offer(let to, _, _, _):
            guard try availableChoices(nil).offers.contains(where: { $0.value == to && $0.available }) else {
                throw CompanionServiceError.rejected("Choose an available handoff destination from this computer.")
            }
        case .respond(let id, let accept, _, let agent, let project):
            _ = try row(id, direction: .incoming)
            if accept {
                let choices = try availableChoices(id)
                guard let agent, choices.agents.contains(where: { $0.value == agent && $0.available }),
                      agent != "new_helper" || choices.projects.contains(where: { $0.value == project && $0.available }) else {
                    throw CompanionServiceError.rejected("Choose an available receiving agent and, for a new helper, its project.")
                }
            }
        case .cancel(let id, _): _ = try row(id, direction: .outgoing)
        }
        let receipt = try await runWorkflow(kind, scope: scope, id: clientCommandID, hostID: target.hostID, caps: caps, owner: owner)
        do {
            let result = try CompanionHandoffToolResult(json: receipt.result ?? .null)
            workflowOperations[CompanionCommandKey(hostID: target.hostID, commandID: clientCommandID)]?.unresolved = false
            return result
        }
        catch { throw CompanionServiceError.uncertain("The handoff tool returned a result this device cannot read. Check the original request or the computer.") }
    }

    func checkHandoff(_ target: CompanionTarget, clientCommandID: String) async throws -> CompanionHandoffToolResult {
        let receipt = try await recoverWorkflow(.handoff(target), hostID: target.hostID, id: clientCommandID)
        do {
            let result = try CompanionHandoffToolResult(json: receipt.result ?? .null)
            workflowOperations[CompanionCommandKey(hostID: target.hostID, commandID: clientCommandID)]?.unresolved = false
            return result
        }
        catch { throw CompanionServiceError.uncertain("The original handoff result is unreadable. Check the computer.") }
    }

    func createGroup(_ request: AnnexGroupCreate, hostID: String, clientCommandID: String) async throws -> CompanionGroupCreateResult {
        let scope = WorkflowScope.groupCreate(hostID), key = CompanionCommandKey(hostID: hostID, commandID: clientCommandID)
        let kind = AnnexCommand.Kind.groupCreate(request)
        if let original = workflowOperations[key] {
            guard original.command.kind == kind else { throw CompanionServiceError.rejected("The original group request cannot be changed. Check its result first.") }
            return try await checkGroupCreate(hostID: hostID, clientCommandID: clientCommandID)
        }
        guard !isSuspended, hosts[hostID]?.connection.canOperate == true,
              let caps = capabilities[hostID], let owner = registeredTransportIDs[hostID],
              request.projectID == nil || hosts[hostID]?.projects.contains(where: { $0.id == request.projectID }) == true else {
            throw CompanionServiceError.unavailable("Choose this paired computer or one of its registered projects for the new group.")
        }
        guard !workflowOperations.values.contains(where: { $0.scope == scope && $0.unresolved }) else {
            throw CompanionServiceError.uncertain("Check the original group creation before saving another one.")
        }
        let receipt = try await runWorkflow(kind, scope: scope, id: clientCommandID, hostID: hostID, caps: caps, owner: owner)
        do {
            let result = try CompanionGroupCreateResult(json: receipt.result ?? .null, original: request)
            workflowOperations[CompanionCommandKey(hostID: hostID, commandID: clientCommandID)]?.unresolved = false
            return result
        }
        catch { throw CompanionServiceError.uncertain("The group creation result could not be confirmed. Check its original request or the computer; it may have been created.") }
    }

    func checkGroupCreate(hostID: String, clientCommandID: String) async throws -> CompanionGroupCreateResult {
        let key = CompanionCommandKey(hostID: hostID, commandID: clientCommandID)
        guard case .groupCreate(let request)? = workflowOperations[key]?.command.kind else {
            throw CompanionServiceError.uncertain("The original group request is no longer available. Check the computer.")
        }
        let receipt = try await recoverWorkflow(.groupCreate(hostID), hostID: hostID, id: clientCommandID)
        do {
            let result = try CompanionGroupCreateResult(json: receipt.result ?? .null, original: request)
            workflowOperations[CompanionCommandKey(hostID: hostID, commandID: clientCommandID)]?.unresolved = false
            return result
        }
        catch { throw CompanionServiceError.uncertain("The original group creation result is unreadable. Check the computer; it may have been created.") }
    }

    private func runWorkflow(_ kind: AnnexCommand.Kind, scope: WorkflowScope, id: String, hostID: String, caps: AnnexCapabilities, owner: UUID) async throws -> AnnexCommandReceipt {
        let key = CompanionCommandKey(hostID: hostID, commandID: id)
        guard savedCommands[key] == nil, !expiredCommandIDs.contains(key) else {
            throw CompanionServiceError.rejected("Use a new request after checking the computer's earlier outcomes.")
        }
        let command = AnnexCommand(commandID: id, epoch: caps.epoch, kind: kind)
        do { _ = try command.encoded() }
        catch { throw CompanionServiceError.rejected("This request is incomplete or too large. Review its fields before saving.") }
        if workflowOperations.count >= 256 {
            guard let resolved = workflowOperations.first(where: { !$0.value.unresolved }) else {
                throw CompanionServiceError.unavailable("Finish checking earlier requests before saving another one.")
            }
            // savedCommands retains the original ID: an evicted record can never be admitted for another POST.
            workflowOperations[resolved.key] = nil
        }
        workflowOperations[key] = WorkflowOperation(command: command, scope: scope, transportID: owner)
        savedCommands[key] = command
        let receipt: AnnexCommandReceipt
        do { receipt = try await transport(for: hostID).execute(command) }
        catch AnnexTransportError.commandNotSent, AnnexTransportError.unsupportedCapability, AnnexTransportError.credentialMissing, AnnexTransportError.commandTooLarge, AnnexTransportError.invalidEndpoint {
            workflowOperations[key] = nil; savedCommands[key] = nil
            throw CompanionServiceError.rejected("This request was not sent. Reload the computer's current choices before saving again.")
        }
        catch { throw CompanionServiceError.uncertain("The computer may have received this request. Check its original outcome before saving again.") }
        return try finishWorkflow(receipt, key: key, original: command, owner: owner)
    }

    private func recoverWorkflow(_ scope: WorkflowScope, hostID: String, id: String) async throws -> AnnexCommandReceipt {
        let key = CompanionCommandKey(hostID: hostID, commandID: id)
        guard !isSuspended, hosts[hostID]?.connection.canOperate == true, let operation = workflowOperations[key], operation.scope == scope,
              operation.transportID == registeredTransportIDs[hostID], operation.command.epoch == capabilities[hostID]?.epoch,
              !expiredCommandIDs.contains(key) else {
            throw CompanionServiceError.uncertain("The original computer connection changed. Check the previous result on the computer.")
        }
        let receipt: AnnexCommandReceipt
        do { receipt = try await transport(for: hostID).recoverCommandReceipt(operation.command) }
        catch { throw CompanionServiceError.uncertain("The original request is still unconfirmed. Check it again or review it on the computer.") }
        return try finishWorkflow(receipt, key: key, original: operation.command, owner: operation.transportID)
    }

    private func finishWorkflow(_ receipt: AnnexCommandReceipt, key: CompanionCommandKey, original: AnnexCommand, owner: UUID) throws -> AnnexCommandReceipt {
        guard registeredTransportIDs[key.hostID] == owner, capabilities[key.hostID]?.epoch == original.epoch,
              workflowOperations[key]?.command == original, receipt.version == 1, receipt.epoch == original.epoch, receipt.commandId == original.commandID else {
            throw CompanionServiceError.uncertain("The original computer connection or request changed. Check the computer before saving again.")
        }
        if receipt.status == .rejected { workflowOperations[key]?.unresolved = false }
        if let error = Self.receiptError(receipt) { throw error }
        return receipt
    }

    private func requireGroupRoles(_ target: CompanionGroupTarget) throws -> (AnnexCapabilities, UUID, any AnnexTransporting) {
        guard !isSuspended, hosts[target.hostID]?.connection.canOperate == true,
              let caps = capabilities[target.hostID],
              let owner = registeredTransportIDs[target.hostID],
              hosts[target.hostID]?.groupProjects?.contains(where: { $0.id == target.groupID && $0.isNativeHost }) == true else {
            throw CompanionServiceError.unavailable("Choose a group hosted on this paired computer and reload its roles.")
        }
        return (caps, owner, try transport(for: target.hostID))
    }

    func groupRoles(for target: CompanionGroupTarget) async throws -> CompanionGroupRoleRead {
        let generation = UUID()
        roleReadGenerations[target] = generation; roleReadProofs[target] = nil
        let (caps, owner, transport) = try requireGroupRoles(target)
        do {
            let raw = try await transport.read(.groupRoles(groupID: target.groupID, epoch: caps.epoch))
            guard roleReadGenerations[target] == generation, registeredTransportIDs[target.hostID] == owner,
                  capabilities[target.hostID]?.epoch == caps.epoch else { throw CompanionServiceError.unavailable("The computer connection changed. Reload group roles.") }
            let view = try CompanionGroupRolesView(json: raw, groupID: target.groupID)
            let witness = CompanionRemoteReadWitness(id: generation, epoch: caps.epoch, transportID: owner, revision: view.revision)
            roleReadProofs[target] = RoleReadProof(witness: witness, holderIDs: Set(view.holders.map(\.agentID)))
            return .init(target: target, view: view, witness: witness)
        } catch let error as CompanionServiceError { throw error }
        catch { throw CompanionServiceError.unavailable("Group roles could not be read. Reload them before editing.") }
    }

    func changeGroupRole(_ change: AnnexGroupRoleChange, using read: CompanionGroupRoleRead) async throws -> CompanionGroupRoleResult {
        let key = CompanionCommandKey(hostID: read.target.hostID, commandID: change.operation)
        if let original = roleOperations[key] {
            guard original.change == change, original.target == read.target else { throw CompanionServiceError.rejected("This role operation already belongs to a different change.") }
            return try await checkGroupRole(original.target, operation: change.operation)
        }
        let (caps, owner, transport) = try requireGroupRoles(read.target)
        guard change.groupID == read.target.groupID, let proof = roleReadProofs[read.target], proof.witness == read.witness,
              change.revision == proof.witness.revision, read.view.revision == proof.witness.revision,
              proof.witness.epoch == caps.epoch, proof.witness.transportID == owner else {
            throw CompanionServiceError.rejected("Reload the current group roles before saving a change.")
        }
        guard !roleOperations.values.contains(where: { $0.target == read.target && ($0.outcome?.state != .settled || $0.outcome?.applied == nil) }) else {
            throw CompanionServiceError.uncertain("Check the original role change before saving another one.")
        }
        let knownAgent = hosts[read.target.hostID]?.allAgents.contains { $0.id.agentID == change.agentID } == true
        guard knownAgent || change.mode == .off && proof.holderIDs.contains(change.agentID) else {
            throw CompanionServiceError.rejected("Choose an agent reported by this computer. Only an existing holder's role can be removed after it leaves.")
        }
        _ = try change.json
        if roleOperations.count >= 64 {
            guard let resolved = roleOperations.first(where: { $0.value.outcome?.state == .settled && $0.value.outcome?.applied != nil }) else {
                throw CompanionServiceError.unavailable("Finish checking earlier role changes before saving another one.")
            }
            roleOperations[resolved.key] = nil
        }
        roleReadProofs[read.target] = nil
        roleOperations[key] = RoleOperation(target: read.target, change: change, epoch: caps.epoch, transportID: owner)
        do { try await transport.submitGroupRole(change, epoch: caps.epoch) }
        catch AnnexTransportError.commandNotSent, AnnexTransportError.unsupportedCapability, AnnexTransportError.credentialMissing, AnnexTransportError.commandTooLarge, AnnexTransportError.invalidEndpoint {
            roleOperations[key] = nil
            throw CompanionServiceError.rejected("The role change was not sent. Reload this computer's roles before trying again.")
        }
        catch AnnexTransportError.rateLimited("group_roles_busy"?, _) {
            roleOperations[key] = nil
            throw CompanionServiceError.rejected("The computer has too many recent role changes. Try again later.")
        }
        catch { /* A lost or malformed acknowledgement is recovered only through this original GET. */ }
        return try await checkGroupRole(read.target, operation: change.operation)
    }

    func checkGroupRole(_ target: CompanionGroupTarget, operation: String) async throws -> CompanionGroupRoleResult {
        let key = CompanionCommandKey(hostID: target.hostID, commandID: operation)
        guard !isSuspended, hosts[target.hostID]?.connection.canOperate == true,
              let original = roleOperations[key], original.target == target,
              registeredTransportIDs[target.hostID] == original.transportID,
              capabilities[target.hostID]?.epoch == original.epoch else {
            throw CompanionServiceError.uncertain("The original role change belongs to another computer connection. Check its result on the computer.")
        }
        let checkGeneration = UUID()
        roleOperations[key]?.checkGeneration = checkGeneration
        do {
            let raw = try await transport(for: target.hostID).read(.groupRoleOutcome(groupID: target.groupID, operation: operation, epoch: original.epoch))
            guard registeredTransportIDs[target.hostID] == original.transportID, capabilities[target.hostID]?.epoch == original.epoch,
                  roleOperations[key]?.change == original.change, roleOperations[key]?.checkGeneration == checkGeneration else { throw CompanionServiceError.uncertain("The computer connection changed while checking the original role result.") }
            let outcome = try CompanionGroupRoleOutcome(json: raw, original: original.change)
            roleOperations[key]?.outcome = outcome
            let current: CompanionGroupRoleRead?
            if outcome.state == .settled, outcome.applied != nil { current = try? await groupRoles(for: target) }
            else { current = nil }
            guard registeredTransportIDs[target.hostID] == original.transportID, capabilities[target.hostID]?.epoch == original.epoch,
                  roleOperations[key]?.checkGeneration == checkGeneration else {
                throw CompanionServiceError.uncertain("The computer connection changed while checking the original role result.")
            }
            return .init(outcome: outcome, current: current)
        } catch let error as CompanionServiceError { throw error }
        catch { throw CompanionServiceError.uncertain("The original role change is still unconfirmed. Check its result again.") }
    }

    // MARK: Settings > Dispatcher

    func dispatcherSettings(hostID: String) async throws -> CompanionDispatcherSettings {
        _ = try requireControl(hostID)
        let generation = eventGenerations[hostID]
        do {
            let settings = try CompanionDispatcherSettings(json: try await transport(for: hostID).read(.dispatcherSettings))
            try Task.checkCancellation()
            guard eventGenerations[hostID] == generation else { throw CancellationError() }
            rememberDispatcherSettings(settings, hostID: hostID)
            return settings
        } catch AnnexTransportError.rejected(404, "dispatcher_off"?, _) {
            // As above: a superseded read must not clear what a newer one stored.
            guard !Task.isCancelled, eventGenerations[hostID] == generation else { throw CancellationError() }
            rememberDispatcherSettings(nil, hostID: hostID)
            throw CompanionServiceError.unavailable("The Dispatcher is turned off on the computer. Turn it on first.")
        }
        catch let error as CompanionServiceError { throw error }
        catch is CancellationError { throw CancellationError() }
        catch { throw CompanionServiceError.unavailable(Self.agentReadError(error, subject: "Dispatcher settings")) }
    }
    /// Settings receipts need no extra read unless they conflict with a snapshot observed during the command.
    func updateDispatcher(_ update: AnnexDispatcherUpdate, hostID: String, clientCommandID: String) async throws -> CompanionDispatcherSettings {
        try await dispatcherSettingsCommand(.updateDispatcher(update), hostID: hostID, clientCommandID: clientCommandID)
    }
    func setDispatcherModels(_ models: AnnexDispatcherModels, hostID: String, clientCommandID: String) async throws -> CompanionDispatcherSettings {
        try await dispatcherSettingsCommand(.setDispatcherModels(models), hostID: hostID, clientCommandID: clientCommandID)
    }
    private func dispatcherSettingsCommand(_ kind: AnnexCommand.Kind, hostID: String, clientCommandID: String) async throws -> CompanionDispatcherSettings {
        let previous = hosts[hostID]?.dispatcherSettings
        let receipt = try await execute(kind, id: clientCommandID, hostID: hostID)
        guard let settings = try? CompanionDispatcherSettings(json: receipt.result ?? .null) else {
            throw CompanionServiceError.uncertain("The computer saved this but its settings couldn't be read. Open the settings again to check.")
        }
        // Accept receipts that include intervening changes; resolve conflicting evidence with a fresh read.
        let current = hosts[hostID]?.dispatcherSettings
        if settings.includesChanges(from: previous, to: current) {
            rememberDispatcherSettings(settings, hostID: hostID)
        } else {
            return try await dispatcherSettings(hostID: hostID)
        }
        return settings
    }
    /// One confirmed reset, sent once with the confirmation the person was shown. A stale confirmation does nothing on
    /// the desktop: the settings are read again and returned in `.stale`, so the person can be asked again. Never retried here.
    func resetDispatcher(_ prompt: CompanionDispatcherResetPrompt, clientCommandID: String) async throws -> CompanionDispatcherResetOutcome {
        let hostID = prompt.hostID
        let kind: AnnexCommand.Kind = prompt.reset == .clearChat ? .clearDispatcherChat(expectedState: prompt.expectedState)
            : .forgetDispatcherEverything(expectedState: prompt.expectedState)
        let receipt = try await execute(kind, id: clientCommandID, hostID: hostID, validateReceipt: false)
        if receipt.status == .rejected, receipt.error?.code == "stale_state" {
            throw CompanionDispatcherSettingsError.stale(try await dispatcherSettings(hostID: hostID))
        }
        if let error = Self.receiptError(receipt) { throw error }
        guard let outcome = CompanionDispatcherResetOutcome(prompt.reset, result: receipt.result) else {
            throw CompanionServiceError.uncertain("The computer's result couldn't be read. Open the Dispatcher's settings to check.")
        }
        // Its confirmations are spent; the next ones come from a fresh read.
        _ = try? await dispatcherSettings(hostID: hostID)
        return outcome
    }
    private func rememberDispatcherSettings(_ settings: CompanionDispatcherSettings?, hostID: String) {
        guard hosts[hostID] != nil else { return }
        let previous = hosts[hostID]?.dispatcherSettings
        guard previous != settings || previous?.draftKey != settings?.draftKey else { return }
        hosts[hostID]?.dispatcherSettings = settings
        emitHosts()
    }
    /// Keeps read settings current. `force` reads them even if nothing has asked yet, as after `dispatcher:changed`.
    /// The read runs on its own, so the host's later events never wait behind it.
    private func refreshDispatcherSettings(hostID: String, force: Bool = false) {
        guard capabilities[hostID] != nil else { return }
        let superseded = dispatcherSettingsTasks.removeValue(forKey: hostID)
        superseded?.task.cancel()
        guard hosts[hostID]?.dispatcher?.enabled == true else { rememberDispatcherSettings(nil, hostID: hostID); return }
        // A forced read that this one replaces hasn't stored anything yet, so its request still stands.
        let force = force || superseded?.force == true
        guard force || hosts[hostID]?.dispatcherSettings != nil else { return }
        let token = UUID()
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            _ = try? await self?.dispatcherSettings(hostID: hostID)
            if self?.dispatcherSettingsTasks[hostID]?.token == token { self?.dispatcherSettingsTasks.removeValue(forKey: hostID) }
        }
        dispatcherSettingsTasks[hostID] = (token, force, task)
    }
    /// The Dispatcher as the desktop last described it: its flags from capabilities and `dispatcher:changed`, its agent
    /// from the snapshot. Nil on desktops without `dispatcher` v1, which leaves everything as before.
    private func dispatcherState(hostID: String, icons: [String: CompanionIconReference]?, meta: AnnexJSON?) -> CompanionDispatcher? {
        let base = capabilities[hostID]?.dispatcher
        if knownCapabilities.contains(hostID), base == nil { return nil }
        let value = dispatcherCatalog[hostID]
        guard base != nil || value != nil else { return hosts[hostID]?.dispatcher }
        let enabled = dispatcherEnabled[hostID] ?? base?.enabled ?? false
        let voiceCallActive = enabled && (dispatcherVoiceCallActive[hostID] ?? false)
        var state = CompanionDispatcher(enabled: enabled, newLayout: base?.newLayout ?? true,
                                        projectID: value?["projectId"]?.string ?? value?["agent"]?["projectId"]?.string ?? base?.projectID ?? CompanionDispatcher.defaultProjectID,
                                        voiceCallActive: voiceCallActive)
        if state.isVisible, let entry = value?["agent"], let id = entry["id"]?.string, !id.isEmpty {
            var agent = catalogAgent(entry, target: .init(hostID: hostID, projectID: state.projectID, agentID: id), isQuick: false,
                                     meta: meta?[id], icon: icons?[id])
            agent.isDispatcher = true
            agent.name = CompanionDispatcher.chatDisplayName(entry["name"]?.string)
            // Its orchestration is the desktop's, and locked.
            agent.orchestration = nil
            state.agent = agent
        }
        return state
    }
    /// Only an explicit null confirms shutdown. An omitted field never calls this method.
    private func rememberDispatcher(_ value: AnnexJSON, hostID: String) {
        if value == .null {
            dispatcherEnabled[hostID] = false
            clearDispatcherVoiceCallActive(hostID: hostID)
            dropDispatcher(hostID: hostID)
            return
        }
        guard case .object = value else { return }
        let enabled = value["enabled"]?.boolOrNil
        let resolved = enabled ?? dispatcherEnabled[hostID] ?? capabilities[hostID]?.dispatcher?.enabled ?? false
        // A missing voiceCallActive means no call, rather than keeping a stale lock.
        dispatcherVoiceCallActive[hostID] = value["voiceCallActive"]?.boolOrNil ?? false
        dispatcherVoiceUpdateSequence[hostID, default: 0] &+= 1
        if !resolved {
            dispatcherEnabled[hostID] = false
            dropDispatcher(hostID: hostID)
        } else if value["agent"]?["id"]?.string?.isEmpty == false {
            dispatcherCatalog[hostID] = value
            dispatcherEnabled[hostID] = true
        } else {
            // A starting or partial entry does not revoke the last known identity.
            if let enabled { dispatcherEnabled[hostID] = enabled }
            if dispatcherCatalog[hostID] == nil, enabled == true { dispatcherCatalog[hostID] = value }
        }
    }
    /// Its live status, kept on the remembered entry: REST refreshes never carry the Dispatcher, and the next snapshot may be a while.
    private func rememberDispatcherStatus(_ payload: AnnexJSON, hostID: String) {
        guard let id = Self.statusAgentID(payload), case .object(var dispatcher)? = dispatcherCatalog[hostID],
              case .object(var agent)? = dispatcher["agent"], agent["id"]?.string == id else { return }
        for key in Self.statusFields { if let value = payload[key] { agent[key] = value } }
        // An event without a detailed status has none; an omitted or null one clears the remembered one.
        if payload["detailedStatus"] == nil || payload["detailedStatus"] == .null { agent.removeValue(forKey: "detailedStatus") }
        dispatcher["agent"] = .object(agent)
        dispatcherCatalog[hostID] = .object(dispatcher)
    }
    /// Change events and receipts retain enabled identity; switching off removes its caches.
    /// Returns true when Dispatcher availability or identity changed and needs a catalog/settings refresh;
    /// a `voiceCallActive`-only update returns false so it never drops catalog caches or the open chat.
    @discardableResult
    private func applyDispatcherChange(enabled: Bool, agentID: String?, agent: AnnexJSON? = nil,
                                       voiceCallActive: Bool? = nil, hostID: String) -> Bool {
        guard capabilities[hostID]?.dispatcher != nil || !knownCapabilities.contains(hostID) else { return false }
        let previousEnabled = dispatcherEnabled[hostID] ?? hosts[hostID]?.dispatcher?.enabled
        let cachedID = dispatcherCatalog[hostID]?["agent"]?["id"]?.string
        let reportedID = agent?["id"]?.string ?? agentID
        dispatcherEnabled[hostID] = enabled
        let idChanged = reportedID != nil && cachedID != nil && reportedID != cachedID
        if !enabled || idChanged { dropDispatcher(hostID: hostID) }
        // A missing voiceCallActive means no call, rather than keeping a stale lock.
        dispatcherVoiceCallActive[hostID] = enabled ? (voiceCallActive ?? false) : false
        dispatcherVoiceUpdateSequence[hostID, default: 0] &+= 1
        if enabled, let agent, agent["id"]?.string?.isEmpty == false {
            dispatcherCatalog[hostID] = .object(["agent": agent, "projectId": .string(agent["projectId"]?.string
                ?? hosts[hostID]?.dispatcher?.projectID ?? CompanionDispatcher.defaultProjectID)])
        }
        hosts[hostID]?.dispatcher = dispatcherState(hostID: hostID, icons: iconCatalog[hostID]?.agents, meta: nil)
        emitHosts()
        let hasAgentObject = enabled && agent?["id"]?.string?.isEmpty == false
        let missingCachedAgent = enabled && cachedID == nil
        return previousEnabled != enabled || idChanged || hasAgentObject || missingCachedAgent
    }

    private func clearDispatcherVoiceCallActive(hostID: String) {
        dispatcherVoiceCallActive.removeValue(forKey: hostID)
        dispatcherVoiceUpdateSequence[hostID, default: 0] &+= 1
        if hosts[hostID]?.dispatcher?.voiceCallActive == true {
            hosts[hostID]?.dispatcher?.voiceCallActive = false
        }
    }

    private func dropDispatcher(hostID: String) {
        dispatcherCatalog[hostID] = .null
        clearDispatcherVoiceCallActive(hostID: hostID)
        let projectID = hosts[hostID]?.dispatcher?.projectID ?? capabilities[hostID]?.dispatcher?.projectID ?? CompanionDispatcher.defaultProjectID
        for target in Set(projections.keys).union(buffers.keys).union(historyGenerations.keys) where target.hostID == hostID && target.projectID == projectID {
            projections[target] = nil
            chatBases[target] = nil
            buffers[target] = nil
            bufferHostSequences[target] = nil
            historyGenerations[target] = nil
            readOnly.remove(target)
        }
    }
    /// The `/` menu needs a live session that reports its commands.
    private func slashCommands(_ projection: CompanionChatProjector, target: CompanionTarget) -> [CompanionSlashCommand]? {
        projection.capabilities.contains(.slashCommands) && controlsLiveChat(projection, target: target) ? projection.slashCommands : nil
    }
    /// The composer's controls, while the session is live.
    private func chatControls(_ projection: CompanionChatProjector, target: CompanionTarget) -> CompanionChatControls? {
        controlsLiveChat(projection, target: target) ? projection.controls : nil
    }
    private func controlsLiveChat(_ projection: CompanionChatProjector, target: CompanionTarget) -> Bool {
        capabilities[target.hostID] != nil && !readOnly.contains(target) && projection.capabilities.contains(.chat)
    }
    private func availableCapabilities(_ proposed: CompanionCapabilities, target: CompanionTarget) -> CompanionCapabilities {
        let hostID = target.hostID
        guard let commands = capabilities[hostID]?.commands else { return [] }
        var result = proposed
        if !commands.contains("chat.send") || capabilities[hostID].flatMap(Self.attachmentLimits) == nil { result.remove(.images) }
        if !commands.contains("chat.send") {
            result.subtract([.steer, .queue])
            if !commands.contains("agent.start") { result.remove(.chat) }
        }
        if !commands.contains("agent.start") { result.remove(.wake) }
        if !commands.contains("chat.interrupt") { result.remove(.cancel) }
        if !commands.contains("chat.permission") { result.remove(.approve) }
        if !commands.contains("chat.question") { result.remove(.answer) }
        if !commands.contains("chat.queue.remove") { result.remove(.removeQueued) }
        return result
    }

    /// Images need the upload route and `chat.send`; without either, only text can be sent.
    nonisolated static func attachmentLimits(_ capabilities: AnnexCapabilities) -> CompanionAttachmentLimits? {
        guard let value = capabilities.attachments, value.isUsable, capabilities.commands.contains("chat.send") else { return nil }
        return .init(imageTypes: value.imageTypes, maxImageBytes: value.maxImageBytes, maxCount: min(value.maxCount, CompanionImageLimits.maximumPerMessage))
    }

    /// Reads the desktop's theme colors. A `gradients.accent` CSS gradient, if the desktop adds one, supplies the wash.
    nonisolated static func theme(from json: AnnexJSON?, terminal: AnnexJSON? = nil) -> CompanionDesktopTheme? {
        guard case .object(let values)? = json else { return nil }
        let colors = values.compactMapValues(\.string)
        let gradient = (json?["gradients"]?["accent"]?.string ?? "")
            .matches(of: /#[0-9a-fA-F]{6}/).map { String($0.output) }
        var terminalColors: [String: String]?
        if case .object(let values)? = terminal { terminalColors = values.compactMapValues(\.string) }
        return .transported(colors, gradient: gradient, terminal: terminalColors)
    }

    static func readableError(_ error: Error) -> String {
        guard let error = error as? AnnexTransportError else { return error.localizedDescription }
        switch error {
        case .identityMismatch, .trustRequired, .invalidPin: return "The computer identity could not be verified. Compare the fingerprints on your computer before pairing again."
        case .unauthorized, .credentialMissing: return "Pair this computer again to restore access."
        case .forbidden: return "This computer has not granted mobile control. Pair again using the secure invitation."
        case .disconnected: return "The computer is offline. Reconnect to continue."
        case .responseTooLarge: return "The computer sent more data than your device can accept."
        case .commandTooLarge: return "This command is too large to send. Nothing was sent."
        case .commandNotSent: return "The computer could not be reached. Nothing was sent. Reconnect and try again."
        case .desktopTooOld: return "Update Clubhouse on your computer."
        case .unsupportedCapability: return "This action is not supported by the connected computer."
        case .commandOutcomeUnknown: return "Delivery is unknown. Refresh the conversation to check the result."
        case .pairingRevocationOutcomeUnknown: return "The computer may have ended this pairing, but its reply was lost. Access is kept here so you can check computer settings before forgetting this device."
        case .commandInFlight: return "Another command is being sent to this computer. Try again when it finishes."
        case .invalidEndpoint: return "Enter a valid computer address and port."
        case .rateLimited: return "The computer is busy. Try again in a moment."
        case .rejected(_, let code, _) where code == "persistent_pairing_requires_desktop": return "Remove this remembered pairing in the computer's Annex settings. You can also forget its local access on this device."
        case .rejected(_, "voice_call_active", let message): return voiceCallActiveMessage(message)
        case .rejected(_, _, let message?): return message
        case .rejected(_, "pending_overflow", _): return "There are too many pending requests to show on your device. Review them on the computer, then refresh this conversation."
        case .rejected(let status, let code, _): return "Computer request failed (\(status))\(code.map { ": \($0)" } ?? "")."
        case .persistenceFailed: return "Could not read or save computer access on this device. Try again."
        default: return "The computer connection could not complete. Reconnect and try again."
        }
    }
}

/// "Would like to show you something", for computers that offer `agentArtifacts.presentation`.
extension CompanionLiveService: CompanionArtifactPresentationService {}

/// Artifact comments, for computers that offer them. An older one is never asked.
extension CompanionLiveService: CompanionArtifactCommentService {
    func agentArtifactCommentsSupported(for scope: CompanionAgentArtifactScope) -> Bool {
        agentArtifactScope(for: scope.target) == scope && capabilities[scope.target.hostID]?.supportsAgentArtifactComments == true
    }

    private func commentReply(_ request: AnnexAgentArtifact.Request, scope: CompanionAgentArtifactScope) async throws -> AnnexAgentArtifact.Reply {
        guard agentArtifactCommentsSupported(for: scope) else { throw AnnexTransportError.unsupportedCapability("agentArtifactComments") }
        return try await agentArtifact(request, scope: scope)
    }

    func agentArtifactComments(_ request: CompanionArtifactCommentRequest,
                               scope: CompanionAgentArtifactScope) async throws -> CompanionArtifactCommentResult {
        let reply = try await commentReply(request.wire, scope: scope)
        guard let result = CompanionArtifactCommentResult(reply, people: artifactPeople(on: scope.target.hostID)) else {
            throw AnnexTransportError.malformedResponse
        }
        return result
    }

    func agentArtifactMentionDirectory(_ scope: CompanionAgentArtifactScope) async throws -> CompanionArtifactMentionDirectory? {
        guard case .mentionTargets(let targets) = try await commentReply(.mentionTargets, scope: scope) else {
            throw AnnexTransportError.malformedResponse
        }
        return CompanionArtifactMentionDirectory(targets, scope: scope.target)
    }
}

/// An installed transport, usable only while its registration is current. The service retires the lease
/// synchronously when that registration is replaced, a pairing for the host starts or the host is removed; every
/// later call through it, from any holder, is refused before the underlying transport reads a credential.
/// Disconnecting and observing events carry no credential and stay forwarded.
nonisolated final class CompanionLeasedTransport: AnnexTransporting, @unchecked Sendable {
    private let base: any AnnexTransporting
    private let lock = NSLock()
    private var live = true
    init(_ base: any AnnexTransporting) { self.base = base }
    var isLive: Bool { lock.withLock { live } }
    func retire() { lock.withLock { live = false } }
    private func current() throws -> any AnnexTransporting {
        guard isLive else { throw AnnexTransportError.credentialMissing }
        return base
    }
    func agentArtifact(_ request: AnnexAgentArtifact.Request) async throws -> AnnexAgentArtifact.Reply {
        let reply = try await current().agentArtifact(request)
        guard isLive else { throw AnnexTransportError.credentialMissing }
        return reply
    }
    func events() async -> AsyncThrowingStream<AnnexTransportEvent, Error> { await base.events() }
    func connect() async throws { try await current().connect() }
    func connect(resumingFrom point: AnnexResumePoint?) async throws { try await current().connect(resumingFrom: point) }
    func beginBackgroundLease(_ duration: Duration?) async -> Bool { isLive ? await base.beginBackgroundLease(duration) : false }
    func resumeForeground() async -> Bool { isLive ? await base.resumeForeground() : false }
    func disconnect() async { await base.disconnect() }
    func read(_ route: AnnexReadRoute) async throws -> AnnexJSON { try await current().read(route) }
    func read(_ route: AnnexReadRoute, ifNoneMatch etag: String?) async throws -> AnnexConditionalRead { try await current().read(route, ifNoneMatch: etag) }
    func read(_ route: AnnexReadRoute, maximumBytes: Int) async throws -> AnnexJSON { try await current().read(route, maximumBytes: maximumBytes) }
    func fullEvent(agentID: String, sessionID: String, sequence: Int64) async throws -> AnnexFullEvent {
        try await current().fullEvent(agentID: agentID, sessionID: sessionID, sequence: sequence)
    }
    func agentBuffer(agentID: String) async throws -> AnnexAgentBuffer { try await current().agentBuffer(agentID: agentID) }
    func icon(kind: String, id: String, version: String, ifNoneMatch: String?) async throws -> AnnexHTTPResponse {
        try await current().icon(kind: kind, id: id, version: version, ifNoneMatch: ifNoneMatch)
    }
    func execute(_ command: AnnexCommand) async throws -> AnnexCommandReceipt { try await current().execute(command) }
    func recoverCommandReceipt(_ command: AnnexCommand) async throws -> AnnexCommandReceipt { try await current().recoverCommandReceipt(command) }
    func respondToHelperPermission(agentID: String, requestID: String, allow: Bool) async throws {
        try await current().respondToHelperPermission(agentID: agentID, requestID: requestID, allow: allow)
    }
    func submitGroupRole(_ change: AnnexGroupRoleChange, epoch: String) async throws { try await current().submitGroupRole(change, epoch: epoch) }
    func revokeSessionPairing() async throws { try await current().revokeSessionPairing() }
    func negotiatedCapabilities() async -> AnnexCapabilities? {
        guard isLive else { return nil }
        let value = await base.negotiatedCapabilities()
        return isLive ? value : nil
    }
    func uploadFile(agentID: String, data: Data, filename: String) async throws -> AnnexFileAttachmentUpload {
        let reply = try await current().uploadFile(agentID: agentID, data: data, filename: filename)
        guard isLive else { throw AnnexTransportError.credentialMissing }
        return reply
    }
    func upload(agentID: String, data: Data, mimeType: String) async throws -> AnnexAttachmentUpload {
        let reply = try await current().upload(agentID: agentID, data: data, mimeType: mimeType)
        guard isLive else { throw AnnexTransportError.credentialMissing }
        return reply
    }
    func terminalEvents() async -> AsyncStream<AnnexTerminalEvent> { await base.terminalEvents() }
    func sendTerminal(_ frame: AnnexTerminalFrame) async throws { try await current().sendTerminal(frame) }
    func desktopClientInfo() async -> AnnexPeerClientInfo? { await base.desktopClientInfo() }
    /// A retired lease hands out nothing: a stale pairing's pre-socket capabilities never reach the new one.
    func takeConnectCapabilities() async -> AnnexJSON? { isLive ? await base.takeConnectCapabilities() : nil }
    func supportsShellReattach() async -> Bool? { await base.supportsShellReattach() }
    func probeLiveness(timeout: Duration) async -> Bool { isLive ? await base.probeLiveness(timeout: timeout) : false }
    /// A retired lease stays quiet: a network change can start a retry, which sends the old pairing's credential.
    func updateNetworkPath(_ path: AnnexNetworkPathSnapshot) async { if isLive { await base.updateNetworkPath(path) } }
    func voice(_ route: AnnexVoiceRoute, body: Data?) async throws -> AnnexHTTPResponse { try await current().voice(route, body: body) }
    func managedHooks(projectID: String, agentID: String, body: Data) async throws -> AnnexHTTPResponse {
        try await current().managedHooks(projectID: projectID, agentID: agentID, body: body)
    }
    func sendVoiceHeartbeat(sessionID: String, seq: Int, playbackDrained: Bool) async throws {
        try await current().sendVoiceHeartbeat(sessionID: sessionID, seq: seq, playbackDrained: playbackDrained)
    }
}

/// Time for the safety refresh cadence and the pending-snapshot wait: `now` is continuous, so it counts time the phone slept (AnnexClock's monotonic
/// time doesn't), and `timer` waits out the rest of an interval.
nonisolated struct CompanionRefreshClock: Sendable {
    var now: @Sendable () -> ContinuousClock.Instant
    var timer: AnnexClock
    static let live = CompanionRefreshClock(now: { .now }, timer: .live)
}
