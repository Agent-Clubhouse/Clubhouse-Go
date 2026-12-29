import SwiftUI
import Framebriar
import FramebriarUI
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

#if DEBUG
@MainActor enum CompanionAppRootBuildProbe {
    static var recordRootBody: (@MainActor () -> Void)?
    static var recordVoiceHostBody: (@MainActor () -> Void)?
}
#endif

/// Narrowly observed root preferences (#1204).
/// SwiftUI's `@AppStorage` falls back to unfiltered `UserDefaults.didChangeNotification` for
/// dot-separated keys, invalidating `CompanionAppRoot` and `CompanionVoiceHost` on every
/// unrelated `UserDefaults.standard` write (such as per-keystroke draft journaling). This reader
/// listens once and mutates a stored property only when its own value actually changes.
@MainActor @Observable final class CompanionRootSettings {
    nonisolated deinit {
        Task { @MainActor [observerCleanup] in
            observerCleanup?()
        }
    }

    static let welcomeDoneKey = "companion.welcomeDone"

    @ObservationIgnored private let defaults: UserDefaults
    // Assigned once synchronously during MainActor init; cleared on MainActor stop before release.
    // Final release copies the closure by value into Task @MainActor without capturing self.
    @ObservationIgnored nonisolated(unsafe) private var observerCleanup: (@MainActor @Sendable () -> Void)?

    private(set) var shakeFeedbackEnabled: Bool
    private(set) var shakeAttachesScreenshot: Bool
    private(set) var voiceEnabled: Bool
    private(set) var voiceGroupEnabled: Bool
    private(set) var welcomeDone: Bool

    init(defaults: UserDefaults = .standard, notifications: NotificationCenter = .default) {
        self.defaults = defaults
        self.shakeFeedbackEnabled = Self.bool(in: defaults, forKey: CompanionFeedback.shakePreferenceKey, default: true)
        self.shakeAttachesScreenshot = Self.bool(in: defaults, forKey: CompanionFeedback.shakeScreenshotPreferenceKey, default: true)
        self.voiceEnabled = CompanionVoiceSetting.isEnabled(in: defaults)
        self.voiceGroupEnabled = defaults.bool(forKey: CompanionVoiceGroupSetting.key)
        self.welcomeDone = defaults.bool(forKey: Self.welcomeDoneKey)
        let observer = notifications.addObserver(forName: UserDefaults.didChangeNotification, object: defaults, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncFromDefaults() }
        }
        observerCleanup = { notifications.removeObserver(observer) }
    }

    func stop() {
        observerCleanup?()
        observerCleanup = nil
    }

    func markWelcomeDone() {
        defaults.set(true, forKey: Self.welcomeDoneKey)
        if !welcomeDone { welcomeDone = true }
    }

    func syncFromDefaults() {
        let shake = Self.bool(in: defaults, forKey: CompanionFeedback.shakePreferenceKey, default: true)
        if shakeFeedbackEnabled != shake { shakeFeedbackEnabled = shake }
        let screenshot = Self.bool(in: defaults, forKey: CompanionFeedback.shakeScreenshotPreferenceKey, default: true)
        if shakeAttachesScreenshot != screenshot { shakeAttachesScreenshot = screenshot }
        let voice = CompanionVoiceSetting.isEnabled(in: defaults)
        if voiceEnabled != voice { voiceEnabled = voice }
        let group = defaults.bool(forKey: CompanionVoiceGroupSetting.key)
        if voiceGroupEnabled != group { voiceGroupEnabled = group }
        let welcome = defaults.bool(forKey: Self.welcomeDoneKey)
        if welcomeDone != welcome { welcomeDone = welcome }
    }

    private static func bool(in defaults: UserDefaults, forKey key: String, default fallback: Bool) -> Bool {
        defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key)
    }
}

@MainActor @Observable final class CompanionRuntime {
    nonisolated deinit {
        // Keep owned subtrees alive until a real main-actor task, avoiding the iOS 26.0
        // isolated-deinit task-local runtime bug during UIKit's deferred root destruction.
        Task { @MainActor [feedback, appTelemetry, feedbackPresenter, store, service, lifecycle, voice, groupCall, rootSettings, networkPath, terminationCleanup] in
            terminationCleanup?()
            networkPath.stop()
            rootSettings.stop()
            groupCall.shutdown()
            voice.shutdown()
            feedbackPresenter.stop()
            store.shutdown()
            appTelemetry?.stop()
            await lifecycle.settle()
            await service.shutdown()
            withExtendedLifetime((feedback, appTelemetry, feedbackPresenter, store, lifecycle, voice, groupCall, rootSettings)) {}
        }
    }

    private let terminationNotifications: NotificationCenter
    let telemetryExporter: AnnexOTLPExporter
    /// Owns the exporter's sessions, including the one bounded best-effort flush on entering the background.
    let telemetryPump: CompanionTelemetryPump
    let feedback: FeedbackModel?
    /// Enrollment-gated Framebriar telemetry; nil in test mode or when feedback isn't configured.
    let appTelemetry: CompanionTelemetry?
    let feedbackPresenter: CompanionFeedbackPresenter
    let service: CompanionLiveService
    let store: CompanionStore
    let registry: AnnexTransportRegistry
    let lifecycle: CompanionLifecycle
    /// One monitor for every computer's connection; started with the runtime.
    private let networkPath: any AnnexNetworkPathMonitoring
    let preferences: CompanionPreferences
    /// Narrowly observed root preferences (#1204); avoids unfiltered `@AppStorage` invalidations.
    let rootSettings: CompanionRootSettings
    /// Voice calls (#1024). Idle unless the person starts a call from the Dispatcher composer.
    let voice: CompanionVoiceController
    /// Group calls (#5189): adds a Dispatcher to the live call. Owns only the added leg; idle until Add.
    let groupCall: CompanionGroupCallController
    /// Which computers can take a call now (#1061).
    let voiceAvailability: CompanionVoiceAvailability
    var voiceTarget: CompanionTarget?
    var voiceMinimized = false
    /// The scene is in the background but a live call keeps the paired connection up for its events.
    private var backgroundDeferredForVoice = false
    private var isInBackground = false
    // Assigned once by guarded MainActor start; the strong method call prevents final release
    // during the write. The deinit only copies it into the MainActor cleanup task.
    nonisolated(unsafe) private var terminationCleanup: (@MainActor @Sendable () -> Void)?
    var pairingInvitation: CompanionPairingInvitation?
    func receiveInvitation(_ link: CompanionPairingLink, origin: CompanionPairingInvitation.Origin) {
        pairingInvitation?.cancel()
        pairingInvitation = CompanionPairingInvitation(link: link, origin: origin)
    }
    /// A `clubhousego://pair` link opened from outside the app. False for anything else, which is ignored.
    func openPairingURL(_ url: URL) -> Bool {
        if let link = CompanionPairingLink(url: url) { receiveInvitation(link, origin: .externalLink) }
        else if CompanionPairingLink.needsNewerApp(url: url) { pairingLinkNeedsUpdate = true }
        else { return false }
        return true
    }
    func cancelInvitation(_ id: UUID? = nil) {
        guard id == nil || pairingInvitation?.id == id else { return }
        pairingInvitation?.cancel(); pairingInvitation = nil
    }
    func compareInvitation(_ id: UUID, confirmed: Bool) {
        guard pairingInvitation?.id == id else { return }
        pairingInvitation?.setComparison(confirmed)
    }
    var restoreError: String? { didSet { settleErrorAlert() } }
    /// Saving what a computer reported about the network failed; restoring had nothing to do with it.
    var networkError: String? { didSet { settleErrorAlert() } }
    private enum ErrorAlert { case restore, network }
    /// The error whose alert is up. An alert that is up is never swapped for the other one mid-presentation
    /// (UIKit can't present the replacement in the same pass, so it would never appear); the other error waits
    /// until the first is acknowledged. When both arrive together the restore failure goes first.
    private var errorAlert: ErrorAlert?
    private func settleErrorAlert() {
        switch errorAlert {
        case .restore? where restoreError != nil, .network? where networkError != nil: return
        default: errorAlert = restoreError != nil ? .restore : (networkError != nil ? .network : nil)
        }
    }
    var showsRestoreError: Bool { errorAlert == .restore }
    var showsNetworkError: Bool { errorAlert == .network }
    /// A pairing link this version can't read; the pairing sheet shows it.
    var pairingLinkNeedsUpdate = false
    var isRestoring = false
    private(set) var sessionHosts: Set<String> = []
    private(set) var restoredHostIDs: Set<String>?
    #if DEBUG
    private(set) var launchKeychainDiagnostic: CompanionLaunchKeychainDiagnostic?
    #endif
    var externalLaunchDiagnosticJSON: String? {
        #if DEBUG
        launchKeychainDiagnostic?.json
        #else
        nil
        #endif
    }
    private var externalRestoreFailureAcknowledged = false
    var externalLaunchRestorationReady: Bool {
        (restoredHostIDs != nil || externalRestoreFailureAcknowledged) && !isRestoring && restoreError == nil && networkError == nil
    }
    var externalLaunchRestorationFailed: Bool { externalRestoreFailureAcknowledged && restoredHostIDs == nil }
    func acknowledgeRestoreError() {
        if restoredHostIDs == nil && !isRestoring { externalRestoreFailureAcknowledged = true }
        restoreError = nil
    }
    func acknowledgeNetworkError() { networkError = nil }
    private var started = false
    private var rediscovering: Set<String> = []
    /// Hosts whose connection failed while only their saved routes were being tried: they need the nearby search too.
    private var rediscoverNearby: Set<String> = []
    /// Hosts that stalled while a search was already running, perhaps one frozen since the app was last open: their
    /// saved routes are tried again on the current network.
    private var retrySavedRoutes: Set<String> = []
    private var nextRediscovery: [String: Date] = [:]
    private var networkRegistrationSyncTask: Task<Void, Never>?
    private var networkRegistrationSyncRequested = false
    private var reapplyingDeferredNetworkSync = false
    private var deferredNetworkReapplyRequested = false
    private let isProtectedDataAvailable: @MainActor () -> Bool

    init(registry: AnnexTransportRegistry = AnnexTransportRegistry(pairings: KeychainAnnexPairingStore()), persistsDrafts: Bool = true, voice: CompanionVoiceController? = nil, voiceAvailability: CompanionVoiceAvailability? = nil, terminationNotifications: NotificationCenter = .default, isProtectedDataAvailable: (@MainActor () -> Bool)? = nil, rootSettings: CompanionRootSettings? = nil,
         backgroundTasks: (any CompanionBackgroundTasking)? = nil, graceDuration: Duration = CompanionLifecycle.defaultGraceDuration,
         lifecycleClock: AnnexClock = .live, networkPath: (any AnnexNetworkPathMonitoring)? = nil) {
        self.networkPath = networkPath ?? CompanionSystemNetworkPath()
        self.terminationNotifications = terminationNotifications
        self.isProtectedDataAvailable = isProtectedDataAvailable ?? { UIApplication.shared.isProtectedDataAvailable }
        self.rootSettings = rootSettings ?? CompanionRootSettings(defaults: .standard)
        let telemetryExporter = AnnexOTLPExporter()
        self.telemetryExporter = telemetryExporter
        self.telemetryPump = CompanionTelemetryPump(exporter: telemetryExporter, backgroundTasks: CompanionUIKitBackgroundTasks())
        #if DEBUG
        assert(!UIApplication.shared.supportsMultipleScenes, "CompanionRuntime requires a single app scene")
        let feedback = CompanionSceneTestSupport.makeFeedback?() ?? (persistsDrafts ? CompanionFeedback.makeModel() : nil)
        #else
        let feedback = persistsDrafts ? CompanionFeedback.makeModel() : nil
        #endif
        self.feedback = feedback?.model
        self.appTelemetry = feedback?.telemetry
        appTelemetry?.start()
        self.feedbackPresenter = CompanionFeedbackPresenter(model: self.feedback)
        self.registry = registry
        // Integration runs keep their sort, order and theme choices out of the real app's defaults.
        #if DEBUG
        let testState = CompanionSceneTestSupport.makeStoreAndPreferences?()
        self.preferences = testState?.preferences ?? (persistsDrafts ? CompanionPreferences() : CompanionPreferences(defaults: UserDefaults(suiteName: "companion-integration") ?? .standard))
        #else
        self.preferences = persistsDrafts ? CompanionPreferences() : CompanionPreferences(defaults: UserDefaults(suiteName: "companion-integration") ?? .standard)
        #endif
        let service = CompanionLiveService(appearanceCache: self.preferences.appearanceCache,
                                           lastSeenCache: self.preferences.lastSeenCache)
        self.service = service
        var liveBroker: CompanionLiveVoiceBroker?
        #if DEBUG
        if let voice {
            self.voice = voice
        } else if CompanionVoiceMockScenario.isRequested {
            self.voice = CompanionVoiceMockScenario.makeController()
        } else {
            let broker = Self.makeLiveVoiceBroker(service: service)
            liveBroker = broker
            self.voice = Self.makeLiveVoice(broker: broker, service: service)
        }
        let availability = voiceAvailability ?? (CompanionVoiceMockScenario.isRequested
            ? CompanionVoiceMockScenario.makeAvailability() : Self.makeLiveVoiceAvailability(service: service))
        #else
        let broker = Self.makeLiveVoiceBroker(service: service)
        liveBroker = broker
        self.voice = Self.makeLiveVoice(broker: broker, service: service)
        let availability = Self.makeLiveVoiceAvailability(service: service)
        #endif
        self.voiceAvailability = availability
        self.groupCall = Self.makeGroupCall(voice: self.voice, service: service, broker: liveBroker, availability: availability)
        self.lifecycle = CompanionLifecycle(backgroundTasks: backgroundTasks ?? CompanionUIKitBackgroundTasks(),
                                            graceDuration: graceDuration, clock: lifecycleClock, transition: { active in
            if active {
                await service.resume()
                // Only now can a computer be asked again (#1061). Cancelled: the app left before this finished.
                if !Task.isCancelled { availability.foregrounded(enabledLocally: CompanionVoiceSetting.isEnabled) }
            }
            else {
                // Inside the grace window the connections still answer, so availability stops only here.
                availability.suspended()
                await service.suspend()
            }
        }, onGraceStart: { service.beginGrace() }, onWakeFromGrace: { await service.returnFromGrace() })
        #if DEBUG
        if let testState {
            self.store = testState.store
        } else {
            self.store = CompanionStore(service: service, draftPersistence: persistsDrafts ? CompanionLocalDrafts() : nil)
        }
        #else
        self.store = CompanionStore(service: service, draftPersistence: persistsDrafts ? CompanionLocalDrafts() : nil)
        #endif
        #if DEBUG
        CompanionSceneTestSupport.didCreateRuntime?(self)
        #endif
    }
    private static func makeGroupCall(voice: CompanionVoiceController, service: CompanionLiveService,
                                      broker: CompanionLiveVoiceBroker?, availability: CompanionVoiceAvailability) -> CompanionGroupCallController {
        #if DEBUG
        if CompanionVoiceGroupMockScenario.isRequested {
            return CompanionVoiceGroupMockScenario.makeController(voice: voice, isEnabled: { CompanionVoiceGroupSetting.isEnabled })
        }
        #endif
        // Without the live voice broker (an injected or mock 1:1 call) there is no session pairing to use: unavailable.
        guard let broker else {
            return CompanionGroupCallController(voice: voice, transport: CompanionUnavailableGroupCallTransport(),
                                                makePeer: { CompanionWebRTCVoicePeer() }, isEnabled: { CompanionVoiceGroupSetting.isEnabled })
        }
        // The live transport (voice-group-v1 §6) offers Add only with group calls on here AND the host's catalog
        // advertising availability.group.version ≥ 1 and enabled; otherwise it is as unavailable as before.
        let transport = CompanionLiveGroupCallTransport(
            binding: { [weak broker] hostID, sessionID in broker?.pairing(hostID: hostID, sessionID: sessionID) },
            catalog: { [weak availability] hostID in availability?.groupCapability(hostID: hostID) },
            isEnabled: { CompanionVoiceGroupSetting.isEnabled }) { [weak service] binding, route, body in
            guard let service else { throw AnnexTransportError.disconnected }
            return try await service.voice(binding: binding, route: route, body: body)
        }
        service.onVoiceGroupSnapshot = { [weak transport] hostID, payload in transport?.receive(hostID: hostID, payload: payload) }
        return CompanionGroupCallController(voice: voice, transport: transport,
                                            makePeer: { CompanionWebRTCVoicePeer() }, isEnabled: { CompanionVoiceGroupSetting.isEnabled })
    }
    private static func makeLiveVoiceBroker(service: CompanionLiveService) -> CompanionLiveVoiceBroker {
        CompanionLiveVoiceBroker(binding: { [weak service] hostID in service?.voiceBinding(hostID: hostID) },
                                 heartbeat: { [weak service] binding, sessionID, seq, playbackDrained in
            guard let service else { throw AnnexTransportError.disconnected }
            try await service.voiceHeartbeat(binding: binding, sessionID: sessionID, seq: seq, playbackDrained: playbackDrained)
        }) { [weak service] binding, route, body in
            guard let service else { throw AnnexTransportError.disconnected }
            return try await service.voice(binding: binding, route: route, body: body)
        }
    }
    private static func makeLiveVoice(broker: CompanionLiveVoiceBroker, service: CompanionLiveService) -> CompanionVoiceController {
        let summarySource = CompanionLiveVoiceSummarySource(
            pairing: { [weak broker] hostID, sessionID in broker?.afterCallPairing(hostID: hostID, sessionID: sessionID) }
        ) { [weak service] binding, route in
            guard let service else { throw AnnexTransportError.disconnected }
            return try await service.voice(binding: binding, route: route, body: nil)
        }
        return CompanionVoiceController(
            broker: broker,
            makePeer: { CompanionWebRTCVoicePeer() }, audio: CompanionSystemVoiceAudio(),
            pathMonitor: CompanionSystemVoicePath(), disclosure: CompanionVoiceDefaultsDisclosure(),
            summarySource: summarySource,
            // #1040: the system call UI for outgoing calls; off (or a refused start) keeps the in-app-only path.
            systemCall: CompanionVoiceCallKitSwitch.isEnabled ? CompanionCallKitVoiceCall.shared : nil)
    }

    private static func makeLiveVoiceAvailability(service: CompanionLiveService) -> CompanionVoiceAvailability {
        CompanionVoiceAvailability(binding: { [weak service] hostID in service?.voiceBinding(hostID: hostID) },
                                   fetch: { [weak service] binding in
            guard let service else { throw AnnexTransportError.disconnected }
            return try await CompanionVoiceWire.negotiated(binding: binding) { route, body in
                try await service.voice(binding: binding, route: route, body: body)
            }
        })
    }

    func voiceWillStart() {
        #if DEBUG
        if CompanionVoiceMockScenario.isRequested { return }
        #endif
        CompanionVoiceNotifications.prepare()
    }

    /// Notification permission is only useful during a call, so it's asked for here, not at launch; and only once
    /// the call is live, so nothing comes between the mic tap and the call (#1061).
    func voiceDidGoLive() {
        #if DEBUG
        if CompanionVoiceMockScenario.isRequested { return }
        #endif
        CompanionVoiceNotifications.requestPermission()
    }

    /// SwiftUI can retain presentation values after the root is unmounted. Those values own the
    /// call graph, but must not extend the app runtime's lifetime or keep its feedback/transport work alive.
    func makeVoiceHost(enabled: Bool, groupEnabled: Bool = false) -> CompanionVoiceHost {
        CompanionVoiceHost(voice: voice, store: store, enabled: enabled,
                           target: Binding(get: { [weak self] in self?.voiceTarget },
                                           set: { [weak self] in self?.voiceTarget = $0 }),
                           minimized: Binding(get: { [weak self] in self?.voiceMinimized ?? false },
                                              set: { [weak self] in self?.voiceMinimized = $0 }),
                           availability: voiceAvailability,
                           willStart: { [weak self] in self?.voiceWillStart() },
                           didGoLive: { [weak self] in self?.voiceDidGoLive() },
                           group: groupCall,
                           groupEnabled: groupEnabled)
    }

    private func wireVoice() {
        voice.deferRelease = CompanionVoiceController.releaseAfterDismissal
        service.onVoiceEvent = { [weak self] hostID, event in self?.voice.handle(event, hostID: hostID) }
        // Every registration path (pairing, restore, membership sync, relocation) goes through service.register,
        // which calls this before installing a transport that does not continue the current pairing.
        service.onVoicePairingReplaced = { [weak self] hostID in
            self?.voice.pairingReplaced(hostID)
            self?.voiceAvailability.pairingChanged(hostID: hostID)
        }
        voice.onAttention = { [weak self] item in
            guard let self, self.isInBackground else { return }
            let host = self.store.hosts.first { $0.id == item.hostID }
            let name = item.resolve(on: host).agentName
            CompanionVoiceNotifications.approvalNeeded(agentName: name, hostName: host?.name ?? "your computer",
                                                       hostID: item.hostID, agentID: item.agentID)
        }
        voice.onReleased = { [weak self] in
            // The call kept the connection up in the background; now let the normal suspension run.
            guard let self, self.backgroundDeferredForVoice else { return }
            self.backgroundDeferredForVoice = false
            self.suspendConnections()
        }
        CompanionVoiceNotifications.onOpen = { [weak self] in
            // A tapped approval notification opens straight to the call screen and its card.
            guard let self, self.voice.isPresented else { return }
            self.voiceMinimized = false
        }
        let terminationObserver = terminationNotifications.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.voice.shutdown() }
        }
        let protectedDataObserver = terminationNotifications.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleDeferredNetworkReapply() }
        }
        let notifications = terminationNotifications
        terminationCleanup = {
            notifications.removeObserver(terminationObserver)
            notifications.removeObserver(protectedDataObserver)
        }
    }

    /// Locked only: an unlocked app in the background syncs, and reports failures, as in the foreground.
    private var shouldDeferLockedNetworkSync: Bool {
        !isProtectedDataAvailable()
    }
    /// One re-apply at a time; a trigger that arrives while one runs is served by another pass.
    private func scheduleDeferredNetworkReapply() {
        guard isProtectedDataAvailable() else { return }
        deferredNetworkReapplyRequested = true
        guard !reapplyingDeferredNetworkSync else { return }
        reapplyingDeferredNetworkSync = true
        // Weak between passes, strong only within one.
        Task { [weak self] in
            while let runtime = self, runtime.deferredNetworkReapplyRequested, runtime.isProtectedDataAvailable() {
                runtime.deferredNetworkReapplyRequested = false
                await runtime.reapplyDeferredNetworkSync()
            }
            self?.reapplyingDeferredNetworkSync = false
        }
    }
    private func reapplyDeferredNetworkSync() async {
        guard isProtectedDataAvailable() else { return }
        var reapplied = false
        var syncError: Error?
        do {
            reapplied = try await registry.reapplyDeferredNetworkSync()
        } catch {
            syncError = error
            reapplied = true
        }
        if reapplied {
            if syncError == nil { await registry.introduceNetworkMembers() }
            await syncNetworkRegistrations()
        }
        if let syncError {
            networkError = CompanionLiveService.readableError(syncError)
        }
    }

    /// Background: a call the person started keeps running with the paired connection up; never a hang-up.
    func enterBackground() {
        isInBackground = true
        voice.sceneBackgrounded()
        if voice.keepsConnectionInBackground { backgroundDeferredForVoice = true }
        else { suspendConnections() }
    }
    /// After the grace window. The feedback and telemetry pumps stop at once, on the scene phase.
    private func suspendConnections() { lifecycle.update(.background) }
    func enterForeground() {
        isInBackground = false
        voice.sceneForegrounded()
        // A call kept the connections up, so there is no resume to wait for.
        if backgroundDeferredForVoice { voiceAvailability.foregrounded(enabledLocally: CompanionVoiceSetting.isEnabled) }
        backgroundDeferredForVoice = false
        lifecycle.update(.active)
        scheduleDeferredNetworkReapply()
    }

    func start() async {
        guard !started else { return }
        started = true; isRestoring = true
        wireVoice()
        #if DEBUG
        launchKeychainDiagnostic = .probe()
        #endif
        store.start()
        service.onUnreachable = { [weak self] hostID in Task { await self?.rediscover(hostID: hostID) } }
        service.onConnectStalled = { [weak self] hostID in Task { await self?.rediscover(hostID: hostID, savedRoutesOnly: true) } }
        service.onRoutes = { [weak self] hostID, routes in
            guard let self else { return }
            Task { try? await self.registry.learnRoutes(hostID: hostID, routes.endpoints) }
        }
        service.onNetwork = { [weak self] hostID, snapshot in
            guard let self else { return }
            do {
                let applied = try await self.registry.reconcileNetwork(snapshot, from: hostID, deferWhenLocked: self.shouldDeferLockedNetworkSync)
                if applied {
                    await self.registry.introduceNetworkMembers()
                    await self.syncNetworkRegistrations()
                }
            } catch { self.networkError = CompanionLiveService.readableError(error) }
        }
        service.onNetworkRefusal = { [weak self] hostID in
            guard let self else { return }
            do {
                let applied = try await self.registry.networkPeerNotPaired(hostID: hostID, deferWhenLocked: self.shouldDeferLockedNetworkSync)
                if applied {
                    await self.syncNetworkRegistrations()
                }
            } catch { self.networkError = CompanionLiveService.readableError(error) }
        }
        networkPath.onChange = { [weak service] path in service?.updateNetworkPath(path) }
        networkPath.start()
        service.prepareResume = { [weak self] in await self?.connectCommittedRoutes() ?? [] }
        // An interrupted re-apply, or a sync kept while its computer was busy, retries without
        // waiting for the next unlock or foreground.
        await registry.setDeferredNetworkRetryHandler { [weak self] in
            Task { @MainActor [weak self] in self?.scheduleDeferredNetworkReapply() }
        }
        await registry.setPhoneLockedCheck { [weak self] in await self?.shouldDeferLockedNetworkSync ?? false }
        defer { isRestoring = false }
        // Captured before the registry is read: a re-pair during the restore makes these registrations stale.
        let restoreSnapshot = service.pairingSnapshot()
        do {
            #if DEBUG
            let restored: [AnnexTransportRegistry.Registration]
            if let restore = CompanionSceneTestSupport.restoreRegistrations { restored = try await restore() }
            else { restored = try await registry.restoreSaved() }
            #else
            let restored = try await registry.restoreSaved()
            #endif
            restoredHostIDs = Set(restored.map { $0.host.hostID })
            #if DEBUG
            launchKeychainDiagnostic?.restored()
            #endif
            // Each computer connects on its own, straight to its saved address: one slow or unreachable computer doesn't
            // hold up the others (#1097), and only one that doesn't answer soon has its other routes probed. Each
            // registers against the snapshot taken before the registry read, so a re-pair during the restore still
            // makes its registration stale.
            await withTaskGroup(of: Void.self) { group in
                for registration in restored {
                    group.addTask { @MainActor [weak self] in
                        guard let self else { return }
                        await self.service.register(registration, observedBefore: restoreSnapshot, watchesForStall: true)
                    }
                }
            }
        } catch {
            #if DEBUG
            launchKeychainDiagnostic?.failed(error)
            #endif
            restoreError = CompanionLiveService.readableError(error)
        }
    }
    /// The optional barrier is call-scoped for deterministic sync-race tests; production
    /// always passes nil and never stores an injected callback.
    func syncNetworkRegistrations(afterRead: (@MainActor @Sendable () async -> Void)? = nil) async {
        networkRegistrationSyncRequested = true
        if let task = networkRegistrationSyncTask {
            await task.value
            return
        }
        let task = Task { @MainActor [weak self] in
            defer {
                self?.networkRegistrationSyncTask = nil
                self?.networkRegistrationSyncRequested = false
            }
            // Re-read after every pass with changes or a concurrent request: another membership
            // callback or re-pair may replace a registration while registry.all() or service.register suspends.
            while let runtime = self {
                // Reset before reading so any request arriving while this pass suspends forces another pass.
                runtime.networkRegistrationSyncRequested = false
                // Captured before the registry is read: a re-pair while this pass suspends makes its reads stale.
                let snapshot = runtime.service.pairingSnapshot()
                let registrations = await runtime.registry.all()
                await afterRead?()
                let current = Set(registrations.map { $0.host.hostID })
                let removed = runtime.service.registeredHostIDs.subtracting(current)
                // A host being paired is installed by its pairing (or by the re-sync when that pairing ends).
                let changed = registrations.filter { !runtime.service.hasRegistration($0) && !runtime.service.isPairing(hostID: $0.host.hostID) }
                if removed.isEmpty && changed.isEmpty {
                    if runtime.networkRegistrationSyncRequested { continue }
                    return
                }
                for id in removed {
                    runtime.voice.hostRemoved(id)
                    runtime.service.remove(hostID: id)
                    runtime.voiceAvailability.removed(hostID: id)
                    runtime.restoredHostIDs?.remove(id)
                    runtime.sessionHosts.remove(id)
                    if runtime.store.selection?.hostID == id { runtime.store.selection = nil }
                }
                for registration in changed {
                    runtime.restoredHostIDs?.insert(registration.host.hostID)
                    // Rebinding the sender cancels its old event/refresh task. The
                    // replacement must connect outside that cancelled caller task.
                    await Task { [service = runtime.service] in await service.register(registration, observedBefore: snapshot) }.value
                }
            }
        }
        networkRegistrationSyncTask = task
        await task.value
    }
    /// The desktop at the first of its saved routes that answers with its pinned certificate, so away from home it
    /// moves to Tailscale instead of waiting out the home address. `shouldMove` is asked once a better route has
    /// answered, right before the move is saved: the current one may have connected meanwhile.
    private func answeringRoute(for registration: AnnexTransportRegistry.Registration, grace: Duration = .milliseconds(300),
                                shouldMove: @MainActor () -> Bool = { true }) async -> AnnexTransportRegistry.Registration {
        let routes = await registry.routes(for: registration.host.hostID)
        #if DEBUG
        let probe = CompanionSceneTestSupport.probeRoute ?? { try await AnnexTrustProbe.inspect(endpoint: $0) }
        #else
        let probe: @Sendable (AnnexEndpoint) async throws -> AnnexCertificatePin = { try await AnnexTrustProbe.inspect(endpoint: $0) }
        #endif
        guard !Task.isCancelled, routes.count > 1,
              let best = await AnnexRediscovery.firstAnswering(registration.host, routes: routes, grace: grace, probe: probe),
              !Task.isCancelled, !best.sameAddress(as: registration.host.endpoint), shouldMove() else { return registration }
        return (try? await registry.relocate(hostID: registration.host.hostID, to: best)) ?? registration
    }
    /// Back in the foreground. A move cut short by backgrounding may have saved its new route without connecting it, and
    /// has retired the transport still installed here: those computers connect on the saved route. This asks only the
    /// registry, never a computer, so the rest reconnect right away; a route that doesn't answer is replaced per host.
    private func connectCommittedRoutes() async -> Set<String> {
        guard !isRestoring else { return [] }
        let snapshot = service.pairingSnapshot()
        let committed = await registry.all().filter { !service.hasRegistration($0) && !service.isPairing(hostID: $0.host.hostID) }
        guard !Task.isCancelled else { return [] }
        for registration in committed {
            Task { [service] in await service.register(registration, observedBefore: snapshot, watchesForStall: true) }
        }
        return Set(committed.map { $0.host.hostID })
    }
    /// Moves every desktop to a route that answers, waiting for all of them. Foregrounding doesn't: see `resume()`.
    // The optional resolver is call-scoped for deterministic route-race tests; production
    // uses the existing pinned route probe and never stores an injected callback.
    func switchToAnsweringRoutes(resolveRoute: (@MainActor (AnnexTransportRegistry.Registration) async -> AnnexTransportRegistry.Registration)? = nil) async -> Set<String> {
        // Every computer's routes resolve side by side; each still commits only its own current registration (#1097).
        let registrations = await registry.all()
        return await withTaskGroup(of: String?.self) { group in
            for registration in registrations {
                group.addTask { @MainActor [weak self] in
                    await self?.switchToAnsweringRoute(registration, resolveRoute: resolveRoute)
                }
            }
            var moved: Set<String> = []
            for await id in group { if let id { moved.insert(id) } }
            return moved
        }
    }
    /// The host this moved to a new registration, or nil when it stays.
    private func switchToAnsweringRoute(_ registration: AnnexTransportRegistry.Registration,
                                        resolveRoute: (@MainActor (AnnexTransportRegistry.Registration) async -> AnnexTransportRegistry.Registration)?) async -> String? {
        guard !Task.isCancelled else { return nil }
        let best = if let resolveRoute { await resolveRoute(registration) } else { await answeringRoute(for: registration) }
        guard !Task.isCancelled else { return nil }
        let current = await registry.all().first { $0.host.hostID == best.host.hostID }
        guard !Task.isCancelled else { return nil }
        // Route resolution suspends: a newer pairing/relocation may now own this host.
        guard current?.transportID == best.transportID else { return nil }
        // A cancelled earlier relocation may have committed its new route only in the registry.
        // The exact transport identity changes with that route; presence alone is insufficient.
        guard !service.hasRegistration(best) else { return nil }
        await service.register(best)
        return best.host.hostID
    }
    /// `name` is the desktop's, shown on this phone. The desktop is told this phone's own name.
    func pair(host: TrustedAnnexHost, pin: String, name: String?, remember: Bool) async throws {
        try await pair(host: host, pin: pin, names: CompanionPairingNames(deviceName: preferences.pairingAlias, desktopName: name), remember: remember)
    }
    private func pair(host: TrustedAnnexHost, pin: String, names: CompanionPairingNames, routes: [AnnexEndpoint] = [], remember: Bool, confirmation: AnnexPairingConfirmation? = nil, invitationID: UUID? = nil) async throws {
        // The registry may store the new credential before this registration reaches the service, and an
        // installed transport reads its credential at send time. So the host's installed transport is retired
        // for the whole pairing, and on every exit (including cancellation or a throw after the registry
        // committed) the service is re-synchronised from the registry unless the committed registration is the
        // one installed. That re-sync runs outside this (possibly cancelled) task.
        service.beginPairing(hostID: host.hostID)
        var committed: AnnexTransportRegistry.Registration?
        defer {
            // The new pairing answers only once the hold is released.
            defer { voiceAvailability.pairingChanged(hostID: host.hostID) }
            if service.finishPairing(hostID: host.hostID, committed: committed) {
                Task { [weak self] in await self?.syncNetworkRegistrations() }
            }
        }
        var registration = try await registry.pair(host: host, pin: pin, alias: names.alias, label: names.desktopLabel, routes: routes,
                                                   persistence: remember ? .persistent : .sessionOnly, confirmation: confirmation)
        if confirmation == nil { committed = registration }
        try confirmation?.check(host)
        try Task.checkCancellation()
        if let confirmation {
            guard pairingInvitation?.id == invitationID else { throw CancellationError() }
            try confirmation.complete(host)
            pairingInvitation = nil
            registration = try await registry.approveInvitationPairing(hostID: host.hostID, confirmation: confirmation)
            committed = registration
        }
        store.invalidateFileStatsForPairing(hostID: host.hostID, inProgress: true)
        defer { store.invalidateFileStatsForPairing(hostID: host.hostID) }
        service.clearAppearance(hostID: host.hostID)
        preferences.clearAppearance(hostID: host.hostID)
        preferences.saveDeviceName()
        if remember { sessionHosts.remove(host.hostID) }
        else { sessionHosts.insert(host.hostID) }
        // A successful current pairing establishes authority even if initial restoration failed.
        // Start with this verified host only; cached identities remain untrusted.
        if restoredHostIDs == nil { restoredHostIDs = [] }
        restoredHostIDs?.insert(host.hostID)
        await service.register(registration, duringPairing: true)
    }
    /// Uses only the currently presented, app-owned invitation decision.
    func pair(invitationID: UUID, remember: Bool) async throws {
        guard pairingInvitation?.id == invitationID, pairingInvitation?.canPair == true else { throw AnnexTransportError.trustRequired }
        let link = pairingInvitation!.link
        let confirmation = try pairingInvitation!.authorize()
        let pin = try AnnexCertificatePin(sha256: link.certificate)
        let routes = link.hosts.compactMap { try? AnnexEndpoint.advertised(host: $0, port: link.port) }
        guard let first = routes.first else { throw AnnexTransportError.trustRequired }
        let candidate = try TrustedAnnexHost(endpoint: first, verifiedHostID: link.identity, verifiedCertificatePin: pin)
        do {
            try confirmation.check(candidate)
            guard let endpoint = await AnnexRediscovery.firstAnswering(candidate, routes: routes, timeout: .seconds(10), probe: {
                try await AnnexTrustProbe.inspect(endpoint: $0)
            }) else { throw CompanionServiceError.unavailable("Couldn't reach this computer. Check its address and your connection.") }
            let host = try TrustedAnnexHost(endpoint: endpoint, verifiedHostID: link.identity, verifiedCertificatePin: pin)
            try confirmation.check(host)
            try Task.checkCancellation()
            try await pair(host: host, pin: link.pin, names: CompanionPairingNames(deviceName: preferences.pairingAlias, link: link), routes: routes, remember: remember, confirmation: confirmation, invitationID: invitationID)
            try confirmation.check(host)
        } catch {
            if confirmation.cancel() {
                do { try await registry.cancelInvitationPairing(hostID: link.identity, confirmation: confirmation) }
                catch {
                    let message = "Couldn't finish removing this pairing on this device. Try again."
                    restoreError = message
                    throw CompanionServiceError.unavailable(message)
                }
            } else {
                restoreError = "Couldn't finish saving this pairing on this device. Try again."
            }
            throw error
        }
    }
    /// Moves one host that is still waiting for its route to another saved route that answers. False when none is better.
    private func moveToSavedRoute(hostID: String, grace: Duration) async -> Bool {
        // Captured before the registry is read: a re-pair while routes are probed makes this registration stale.
        let snapshot = service.pairingSnapshot()
        guard let registration = await registry.all().first(where: { $0.host.hostID == hostID }) else { return false }
        let moved = await answeringRoute(for: registration, grace: grace) {
            service.awaitsRoute(hostID: hostID) && service.isCurrent(snapshot, hostID: hostID)
        }
        guard !moved.host.endpoint.sameAddress(as: registration.host.endpoint) else { return false }
        if !service.hasRegistration(moved) { await service.register(moved, observedBefore: snapshot) }
        return true
    }
    /// A paired desktop stopped answering at its saved address, e.g. the Mac was renamed on the network.
    /// Look for it nearby for a few seconds, at most once a minute; it moves only to an address that
    /// serves the certificate pinned at pairing. `savedRoutesOnly` is for a connection that is merely slow to answer:
    /// it tries the known routes and leaves the attempt running if none is better.
    private func rediscover(hostID: String, savedRoutesOnly: Bool = false) async {
        guard !rediscovering.contains(hostID) else {
            if savedRoutesOnly { retrySavedRoutes.insert(hostID) } else { rediscoverNearby.insert(hostID) }
            return
        }
        rediscovering.insert(hostID)
        defer {
            rediscovering.remove(hostID)
            rediscoverNearby.remove(hostID)
            if retrySavedRoutes.remove(hostID) != nil, service.awaitsRoute(hostID: hostID) {
                Task { [weak self] in await self?.rediscover(hostID: hostID, savedRoutesOnly: true) }
            }
        }
        // Known routes first (Tailscale away from home): fast, and works off the local network. A stalled route has
        // already had its head start, so the others wait less for it.
        if await moveToSavedRoute(hostID: hostID, grace: .milliseconds(savedRoutesOnly ? 100 : 300)) { return }
        guard !savedRoutesOnly || rediscoverNearby.contains(hostID),
              let host = await registry.all().first(where: { $0.host.hostID == hostID })?.host else { return }
        guard Date() >= nextRediscovery[hostID, default: .distantPast] else { return }
        defer { nextRediscovery[hostID] = Date().addingTimeInterval(60) }
        let discovery = AnnexDiscovery()
        discovery.start()
        defer { discovery.stop() }
        var tried: Set<AnnexEndpoint> = []
        for _ in 0..<16 {
            try? await Task.sleep(for: .milliseconds(500)) // poll: moving to AnnexDiscovery.states() changes the window (#854)
            if retrySavedRoutes.remove(hostID) != nil, await moveToSavedRoute(hostID: hostID, grace: .milliseconds(100)) { return }
            let fresh = discovery.discovered.filter { !tried.contains($0.endpoint) }
            tried.formUnion(fresh.map(\.endpoint))
            guard !fresh.isEmpty, let endpoint = await AnnexRediscovery.locate(host, in: fresh, probe: {
                try await AnnexTrustProbe.inspect(endpoint: $0)
            }) else { continue }
            // It may have come back on its own while we looked.
            guard store.hosts.first(where: { $0.id == hostID })?.connection.canOperate != true,
                  let registration = try? await registry.relocate(hostID: hostID, to: endpoint) else { return }
            await service.register(registration)
            return
        }
    }
    func forget(hostID: String) async throws {
        voice.hostRemoved(hostID)
        try await registry.remove(hostID: hostID)
        // Before the service reports the computer gone, while its unsent messages can still be found.
        store.discardUnsent(hostID: hostID)
        sessionHosts.remove(hostID)
        restoredHostIDs?.remove(hostID)
        service.remove(hostID: hostID)
        voiceAvailability.removed(hostID: hostID)
        if store.selection?.hostID == hostID { store.selection = nil }
    }
    func endSession(hostID: String) async throws {
        voice.hostRemoved(hostID)
        try await registry.revokeSessionAndRemove(hostID: hostID)
        sessionHosts.remove(hostID)
        restoredHostIDs?.remove(hostID)
        service.remove(hostID: hostID)
        voiceAvailability.removed(hostID: hostID)
        if store.selection?.hostID == hostID { store.selection = nil }
    }
}

/// Isolates `CompanionRootView.init`'s synchronous reads of `store.hosts` and `preferences` from
/// `CompanionAppRoot.body` so host/agent status updates do not invalidate `CompanionAppRoot` or
/// `CompanionVoiceHost` (#1204).
private struct CompanionAppRootHost: View {
    let store: CompanionStore
    let preferences: CompanionPreferences
    let onPair: () -> Void
    let onSettings: () -> Void
    let pairedHostIDs: Set<String>?
    let externalLaunchReady: Bool
    let externalLaunchRestoreFailed: Bool

    var body: some View {
        CompanionRootView(store: store, preferences: preferences,
                          onPair: onPair, onSettings: onSettings,
                          pairedHostIDs: pairedHostIDs,
                          externalLaunchReady: externalLaunchReady,
                          externalLaunchRestoreFailed: externalLaunchRestoreFailed)
    }
}

struct CompanionAppRoot: View {
    let runtimeLifetime: CompanionStateLifetime<CompanionRuntime>
    private var runtime: CompanionRuntime { runtimeLifetime.value }
    @State private var showPairing = false
    @State private var settingsCapture: CompanionFeedbackSettingsCapture?
    @State private var diagnostics = AnnexDiagnosticSettings.shared
    @State private var showDemo = false
    @State private var externalLaunchDismissal = false
    private var showsWelcome = true
    @Environment(\.scenePhase) private var scenePhase
    private var telemetryInputs: CompanionTelemetryPump.Inputs {
        .init(phase: scenePhase == .active ? .active : scenePhase == .background ? .background : .inactive,
              consent: .init(destination: diagnostics.destination, enabled: diagnostics.remoteEnabled && diagnostics.mode != .off,
                             revision: diagnostics.revision))
    }

    private static var voiceMockEnabled: Bool {
        #if DEBUG
        CompanionVoiceMockScenario.isRequested
        #else
        false
        #endif
    }

    init(runtimeLifetime: CompanionStateLifetime<CompanionRuntime>) {
        self.runtimeLifetime = runtimeLifetime
        #if DEBUG
        let testMode = ProcessInfo.processInfo.arguments.contains("--pairing-review-ui-testing") || ProcessInfo.processInfo.environment["CLUBHOUSE_COMPANION_TEST_INVITATION"] != nil || (ProcessInfo.processInfo.arguments.contains("--scene-runtime-testing") || ProcessInfo.processInfo.arguments.contains("--companion-root-ui-testing"))
        showsWelcome = !testMode
        #endif
    }
    var body: some View {
        #if DEBUG
        let _ = CompanionAppRootBuildProbe.recordRootBody?()
        #endif
        let settings = runtime.rootSettings
        ZStack {
            CompanionAppRootHost(store: runtime.store, preferences: runtime.preferences,
                                 onPair: { [showPairing = $showPairing] in showPairing.wrappedValue = true },
                                 onSettings: { [settingsCapture = $settingsCapture.releasingFeedbackScreenshot] in
                                     settingsCapture.wrappedValue = CompanionFeedbackSettingsCapture(window: CompanionFeedbackPresenter.keyWindow())
                                 }, pairedHostIDs: runtime.restoredHostIDs,
                                 externalLaunchReady: runtime.externalLaunchRestorationReady
                                   && settingsCapture == nil && !showPairing && !showDemo && !externalLaunchDismissal,
                                 externalLaunchRestoreFailed: runtime.externalLaunchRestorationFailed)
                .environment(\.companionDispatcherLaunchDiagnostics, runtime.externalLaunchDiagnosticJSON)
                .modifier(runtime.makeVoiceHost(enabled: settings.voiceEnabled || Self.voiceMockEnabled,
                                                groupEnabled: settings.voiceGroupEnabled))
                .companionFeedbackEntryPoints(runtime.feedbackPresenter)
            if showsWelcome && !settings.welcomeDone && !runtime.store.hasHosts && !runtime.isRestoring {
                CompanionWelcomeView(onPair: { settings.markWelcomeDone(); showPairing = true }, onDemo: { showDemo = true })
                    .companionTheme(runtime.preferences.sharedTheme(hosts: runtime.store.hosts))
                    .transition(.opacity)
            }
        }
            .companionPerformanceLifecycle(store: runtime.store)
            .fullScreenCover(isPresented: $showDemo, onDismiss: { externalLaunchDismissal = false }) {
                CompanionDemoView(onPair: { showDemo = false; settings.markWelcomeDone(); showPairing = true }, onClose: { showDemo = false })
                    .companionTheme(runtime.preferences.sharedTheme(hosts: runtime.store.hosts))
            }
            .sheet(isPresented: $showPairing, onDismiss: { runtime.cancelInvitation(); runtime.pairingLinkNeedsUpdate = false; externalLaunchDismissal = false }) {
                CompanionPairingSheet(runtime: runtime).companionTheme(runtime.preferences.sharedTheme(hosts: runtime.store.hosts))
            }
            .onChange(of: CompanionDispatcherLaunchInbox.shared.pending, initial: true) { _, pending in
                guard pending != nil else { return }
                if settingsCapture != nil || showPairing || showDemo { externalLaunchDismissal = true }
                $settingsCapture.releasingFeedbackScreenshot.wrappedValue = nil
                showPairing = false
                showDemo = false
            }
            .onOpenURL { url in
                guard runtime.openPairingURL(url) else { return }
                $settingsCapture.releasingFeedbackScreenshot.wrappedValue = nil
                showPairing = true
            }
            .sheet(item: $settingsCapture.releasingFeedbackScreenshot, onDismiss: { externalLaunchDismissal = false }) { capture in
                CompanionSettingsSheet(runtime: runtime, initialCapture: capture, pair: { $settingsCapture.releasingFeedbackScreenshot.wrappedValue = nil; showPairing = true })
                    .companionTheme(runtime.preferences.sharedTheme(hosts: runtime.store.hosts))
            }
            .companionFeedbackShake(runtime.feedbackPresenter, enabled: settings.shakeFeedbackEnabled,
                                    suppressed: showPairing || runtime.restoreError != nil || runtime.networkError != nil || runtime.isRestoring,
                                    captureScreen: settings.shakeAttachesScreenshot)
            .overlay(alignment: .top) {
                // Cached computers, or a cached Dispatcher on the visible Dispatch tab, already show their own state;
                // over them the capsule only covers the screen title (#1010).
                if CompanionRestoreNotice.shows(isRestoring: runtime.isRestoring, hasHosts: runtime.store.hasHosts,
                                                tab: runtime.preferences.lastTab,
                                                hasCachedDispatcher: runtime.isRestoring && runtime.preferences.dispatcherDesktops?.isEmpty == false) {
                    ProgressView("Restoring computers…")
                        .padding(.horizontal, 18).padding(.vertical, 12).glassEffect(.regular, in: .capsule).padding()
                        .accessibilityIdentifier("restoring-computers")
                }
            }
            // One alert per error, each acknowledged in one place (its dismissal), so one OK can't clear both.
            .alert("Could not restore computers", isPresented: Binding(get: { runtime.showsRestoreError }, set: { if !$0 { runtime.acknowledgeRestoreError() } })) {
                Button("OK") {}
            } message: { Text(runtime.restoreError ?? "") }
            .alert("Couldn't update your computers", isPresented: Binding(get: { runtime.showsNetworkError }, set: { if !$0 { runtime.acknowledgeNetworkError() } })) {
                Button("OK") {}
            } message: { Text(runtime.networkError ?? "") }
            .task {
                await runtime.start()
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--pairing-review-ui-testing"),
                   ProcessInfo.processInfo.arguments.contains("--pairing-review-camera"),
                   let source = ProcessInfo.processInfo.environment["PAIRING_REVIEW_SAMPLE"],
                   let link = CompanionPairingLink(string: source) {
                    runtime.receiveInvitation(link, origin: .camera)
                    showPairing = true
                }
                await bootstrapIntegrationIfRequested()
                #endif
            }
            // Synchronous at the phase change, so the pump's background task begins before the system can suspend.
            .onChange(of: telemetryInputs, initial: true) { _, inputs in runtime.telemetryPump.update(inputs) }
            .onChange(of: runtime.feedback?.status?.queued) { previous, current in
                guard let feedback = runtime.feedback else { return }
                Task {
                    await CompanionFeedback.deliverNewlyQueued(model: feedback, previous: previous, current: current,
                                                              isBackground: scenePhase == .background)
                }
            }
            // Inactive is a transient foreground interruption (including screenshot previews).
            // Keep the pump alive through it; pause only on background, like the transport.
            .task(id: scenePhase == .background) {
                guard let feedback = runtime.feedback else { return }
                // Synchronous lifecycle checkpointing belongs to CompanionTelemetry, before SDK flush.
                await feedback.setActive(scenePhase != .background)
                guard scenePhase != .background else { return }
                #if DEBUG
                CompanionSceneTestSupport.feedbackPumpChanged?(true)
                defer { CompanionSceneTestSupport.feedbackPumpChanged?(false) }
                #endif
                while !Task.isCancelled {
                    await feedback.tick()
                    runtime.appTelemetry?.tick()
                    do { try await AnnexClock.live.sleep(.seconds(15)) } catch { return }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                runtime.store.purgeRemoteImages()
            }
            // A recreated root must apply its current phase to the surviving runtime,
            // including an initial active phase after the old root suspended it.
            .onChange(of: scenePhase, initial: true) { _, phase in
                switch phase {
                case .active:
                    #if DEBUG
                    AnnexTelemetry.shared.record(.foreground, event: .scenePhaseObserved)
                    #endif
                    runtime.enterForeground()
                case .background:
                    runtime.store.flushDrafts()
                    #if DEBUG
                    AnnexTelemetry.shared.record(.background, event: .scenePhaseObserved)
                    #endif
                    runtime.enterBackground()
                default: runtime.lifecycle.update(.inactive)
                }
            }
    }

    #if DEBUG
    private func bootstrapIntegrationIfRequested() async {
        guard let json = ProcessInfo.processInfo.environment["CLUBHOUSE_COMPANION_TEST_INVITATION"],
              let data = json.data(using: .utf8) else { return }
        if ProcessInfo.processInfo.environment["CLUBHOUSE_E2E_CONNECTION_TRACE"] == "1",
           !CompanionSceneTestSupport.liveConnectionTraceInstalled {
            // Closed diagnostic vocabulary only. XCTest captures stdout in its result bundle: no host, path,
            // invitation, certificate, identity or arbitrary error string is ever written here.
            AnnexTelemetry.shared.setEnabled(true)
            CompanionSceneTestSupport.liveConnectionTraceInstalled = true
            let trace = CompanionLiveConnectionTrace()
            AnnexTelemetry.shared.observeRecords { trace.append($0) }
        }
        struct TestInvitation: Decodable { var host: String; var port: UInt16; var hostID: String; var certificatePin: String; var pin: String; var name: String? }
        do {
            let config = try JSONDecoder().decode(TestInvitation.self, from: data)
            if ProcessInfo.processInfo.environment["CLUBHOUSE_COMPANION_MANUAL_TEST"] == "1" { showPairing = true; return }
            let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: config.host, port: config.port), verifiedHostID: config.hostID,
                                            verifiedCertificatePin: AnnexCertificatePin(sha256: config.certificatePin))
            try await runtime.pair(host: host, pin: config.pin, name: config.name ?? "Integration computer", remember: false)
        } catch { runtime.restoreError = CompanionLiveService.readableError(error) }
    }
    #endif
}

struct CompanionSettingsSheet: View {
    @Bindable var runtime: CompanionRuntime
    var initialCapture: CompanionFeedbackSettingsCapture? = nil
    var pair: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var hostToForget: CompanionHost?
    @State private var hostToEnd: CompanionHost?
    @State private var removingHostID: String?
    @State private var error: String?
    var body: some View {
        NavigationStack {
            List {
                CompanionSettingsSections(store: runtime.store, preferences: runtime.preferences,
                    feedback: runtime.feedback, initialCapture: initialCapture, exporter: runtime.telemetryExporter,
                    sessionHosts: runtime.sessionHosts, removingHostID: removingHostID, operationError: error, pair: pair,
                    forget: { hostToForget = $0 }, endSession: { hostToEnd = $0 })
                    .environment(\.companionVoiceController, runtime.voice)
                if let error { Section { Text(error).foregroundStyle(.red) } }
                CompanionBuildInfoSection()
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .companionSheetChrome(kind: .readOnly, dismissIdentifier: "settings-close", onDismiss: {
                CompanionUIActions.record(.close, on: .settings)
                dismiss()
            })
            .companionTelemetryScreen(.settings)
        }
        .confirmationDialog("Forget \(hostToForget?.name ?? "computer")?", isPresented: $hostToForget.isPresent(), titleVisibility: .visible) {
            if let host = hostToForget {
                Button("Forget computer", role: .destructive) {
                    CompanionUIActions.record(.confirm, on: .desktopSettings)
                    Task {
                        removingHostID = host.id
                        defer { removingHostID = nil }
                        do { try await runtime.forget(hostID: host.id) }
                        catch { self.error = CompanionLiveService.readableError(error) }
                        hostToForget = nil
                    }
                }
            }
        } message: { Text("This removes access from this device. Unsent messages and attachments for it are discarded. Computer trust remains until you disconnect this device in computer settings or stop Annex for a session-only pairing. Running agents are unaffected.") }
        .confirmationDialog("End this session pairing?", isPresented: $hostToEnd.isPresent(), titleVisibility: .visible) {
            if let host = hostToEnd {
                Button("End session pairing", role: .destructive) {
                    CompanionUIActions.record(.confirm, on: .desktopSettings)
                    Task {
                        removingHostID = host.id
                        defer { removingHostID = nil }
                        do { try await runtime.endSession(hostID: host.id) }
                        catch { self.error = CompanionLiveService.readableError(error) }
                        hostToEnd = nil
                    }
                }
            }
        } message: { Text("This asks the computer to revoke this device's session access, then removes it here. Your agents keep running.") }
    }
}


struct CompanionDesktopConnectionActions: View {
    let host: CompanionHost
    var isSessionOnly = false
    var retry: () -> Void
    var forget: () -> Void
    var endSession: () -> Void = {}
    var body: some View {
        Section("Connection details") {
            Text("Verified computer identity").font(.caption).foregroundStyle(.secondary)
            Text(host.id).font(.caption.monospaced()).textSelection(.enabled)
            if let notice = host.snapshotTruncationNotice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("snapshot-truncation-\(host.id)")
            }
        }
        Section {
            Button {
                CompanionUIActions.record(.retry, on: .desktopSettings)
                retry()
            } label: {
                CompanionSettingsRowLabel("Retry", symbol: "arrow.clockwise", tone: .accent)
            }.accessibilityIdentifier("desktop-connection-retry")
            if isSessionOnly, host.canControl {
                Button(role: .destructive) {
                    CompanionUIActions.record(.revokeSession, on: .desktopSettings)
                    endSession()
                } label: {
                    CompanionSettingsRowLabel("End session pairing", symbol: "link.badge.plus", tone: .error)
                }.foregroundStyle(.red).disabled(!host.connection.canOperate)
            }
        }
        Section {
            Button(role: .destructive) {
                CompanionUIActions.record(.forgetDesktop, on: .desktopSettings)
                forget()
            } label: {
                CompanionSettingsRowLabel("Forget on this device", symbol: "trash", tone: .error)
            }.accessibilityIdentifier("desktop-connection-forget")
        }
    }
}

struct CompanionBuildInfoSection: View {
    private let version = CompanionBuildInfo.version()
    private let sha = CompanionBuildInfo.buildSHA()

    var body: some View {
        let text = CompanionBuildInfo.settingsVersion(version: version.version, build: version.build, sha: sha)
        Section {
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity).multilineTextAlignment(.center)
                .listRowBackground(Color.clear)
                .textSelection(.enabled)
                .contextMenu {
                    if let sha {
                        Button("Copy build SHA", systemImage: "doc.on.doc") { UIPasteboard.general.string = sha }
                    } else {
                        Button("Copy version", systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
                    }
                }
                .accessibilityIdentifier("settings-build-version")
                .accessibilityLabel("App \(text)")
                .accessibilityHint(sha == nil ? "Long-press to copy the version." : "Long-press to copy the full build commit.")
        }
    }
}
