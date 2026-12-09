import AVFoundation
import CallKit
import Foundation

// System call UI for OUTGOING voice calls (#1040): lock screen, Dynamic Island, car and Control Center show the call
// with Mute, Hold and End, kept in sync with the in-app call. No incoming calls, PushKit or VoIP push.
// No capability, entitlement or background mode is needed for outgoing CallKit; UIBackgroundModes stays `audio`.
//
// Privacy: the system UI shows only a generic name and a generic handle. No computer, agent, person or device
// detail ever reaches CallKit, and calls never appear in Recents.

/// The single switch for the system call UI. Off means every call uses the in-app-only path, exactly as before.
/// CallKit is not permitted for apps in the China mainland App Store: a later regional rule turns this off there.
@MainActor enum CompanionVoiceCallKitSwitch {
    static var isEnabled = true
}

/// Seam over the one `CXProvider` so hosted tests can drive actions without the system.
@MainActor protocol CompanionCallKitProviding: AnyObject {
    func setDelegate(_ delegate: any CXProviderDelegate)
    /// Makes the provider exist; the system routes the start transaction to it.
    func prepare()
    func reportOutgoingCall(_ id: UUID, startedConnectingAt date: Date?)
    func reportOutgoingCall(_ id: UUID, connectedAt date: Date?)
    func reportCall(_ id: UUID, updated update: CXCallUpdate)
    func reportCall(_ id: UUID, endedAt date: Date?, reason: CXCallEndedReason)
}

/// Seam over `CXCallController`: app-initiated actions go to the system as transactions.
@MainActor protocol CompanionCallKitRequesting: AnyObject {
    func request(_ transaction: CXTransaction) async throws
}

/// The system call UI for one outgoing call at a time, backed by ONE app-wide `CXProvider` (Apple requires one).
@MainActor final class CompanionCallKitVoiceCall: CompanionVoiceSystemCall {
    // ARC-only teardown; the shared instance lives for the app. See docs/isolated-deinit.md.
    nonisolated deinit {}

    /// What the system call UI shows. Generic on purpose: never a computer, agent, person or device name.
    static let displayName = "Clubhouse voice call"
    /// How long a start may wait for the system before the call falls back to the in-app path.
    static let startTimeout: Duration = .seconds(5)

    static func makeConfiguration() -> CXProviderConfiguration {
        let configuration = CXProviderConfiguration()
        configuration.includesCallsInRecents = false
        configuration.supportsVideo = false
        configuration.maximumCallGroups = 1
        configuration.maximumCallsPerCallGroup = 1
        configuration.supportedHandleTypes = [.generic]
        return configuration
    }

    static func makeHandle() -> CXHandle { CXHandle(type: .generic, value: displayName) }

    static func makeCallUpdate() -> CXCallUpdate {
        let update = CXCallUpdate()
        update.remoteHandle = makeHandle()
        update.localizedCallerName = displayName
        update.hasVideo = false
        update.supportsHolding = true
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false
        return update
    }

    /// The app's one system call UI. Created on first use, so a build with the switch off never makes a provider.
    static let shared = CompanionCallKitVoiceCall(provider: CompanionLiveCallKitProvider(), requester: CompanionLiveCallKitRequester())

    var onAction: (@MainActor (CompanionVoiceSystemCallAction) -> Bool)?

    private let provider: any CompanionCallKitProviding
    private let requester: any CompanionCallKitRequesting
    private let makeUUID: @MainActor () -> UUID
    private let startTimeout: Duration
    private let delegate = ProviderDelegate()
    /// The live system call, from its start request until it ends.
    private(set) var callID: UUID?
    /// Calls the app already ended; their End action (if the system still sends one) is only acknowledged.
    private var endingIDs: Set<UUID> = []
    private var pendingStart: (id: UUID, continuation: CheckedContinuation<Bool, Never>, timeout: Task<Void, Never>?)?
    /// What the system's Mute shows for the live call, to avoid echoing its own action back as a transaction.
    private var systemMuted = false
    private var connectedReported = false
    /// The nonsecret start receipt for the current call (#1073), written to the local diagnostics log.
    private(set) var receipt: CompanionSystemCallReceipt?
    /// Whether the system's own call list shows this call as a live outgoing call (`CXCallObserver`).
    private let isRegistered: @MainActor (UUID) -> Bool

    /// The system's call list. One per app, made on first use.
    private static let callObserver = CXCallObserver()
    static func systemListsOutgoingCall(_ id: UUID) -> Bool {
        callObserver.calls.contains { $0.uuid == id && $0.isOutgoing && !$0.hasEnded }
    }

    init(provider: any CompanionCallKitProviding, requester: any CompanionCallKitRequesting,
         makeUUID: @escaping @MainActor () -> UUID = { UUID() }, startTimeout: Duration? = nil,
         isRegistered: (@MainActor (UUID) -> Bool)? = nil) {
        self.provider = provider
        self.requester = requester
        self.makeUUID = makeUUID
        self.startTimeout = startTimeout ?? Self.startTimeout
        self.isRegistered = isRegistered ?? { Self.systemListsOutgoingCall($0) }
        delegate.owner = self
        provider.setDelegate(delegate)
    }

    // MARK: App → system

    func startCall() async -> Bool {
        provider.prepare()
        let id = makeUUID()
        if let pending = pendingStart { pendingStart = nil; pending.timeout?.cancel(); pending.continuation.resume(returning: false) }
        receipt?.fellBack(.cancelled, error: nil)
        receipt = CompanionSystemCallReceipt()
        receipt?.reached(.requested)
        callID = id
        systemMuted = false
        connectedReported = false
        let action = CXStartCallAction(call: id, handle: Self.makeHandle())
        action.isVideo = false
        let transaction = CXTransaction(action: action)
        let requester = requester, timeout = startTimeout
        let started = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let deadline = Task { [weak self] in
                do { try await Task.sleep(for: timeout) } catch { return }
                guard let self, self.pendingStart?.id == id else { return }
                self.receipt?.fellBack(.timeout, error: nil)
                self.resolveStart(id, started: false)
            }
            pendingStart = (id, continuation, deadline)
            Task { [weak self] in
                do {
                    try await requester.request(transaction)
                    if self?.callID == id { self?.receipt?.reached(.accepted) }
                } catch {
                    guard let self, self.pendingStart?.id == id else { return }
                    self.receipt?.fellBack(.requestRejected, error: error)
                    self.resolveStart(id, started: false)
                }
            }
        }
        guard started, callID == id else {
            if callID == id { callID = nil }
            // Already recorded (rejected, timed out, refused in the start action); otherwise superseded or ended.
            receipt?.fellBack(.cancelled, error: nil)
            return false
        }
        provider.reportCall(id, updated: Self.makeCallUpdate())
        provider.reportOutgoingCall(id, startedConnectingAt: nil)
        return true
    }

    func reportConnected() {
        guard let callID, !connectedReported else { return }
        connectedReported = true
        provider.reportOutgoingCall(callID, connectedAt: nil)
        receipt?.reached(.connected)
        // The device evidence for #1073 was a live call with no system call: check the system's own list.
        if isRegistered(callID) { receipt?.reached(.registered) } else { receipt?.fellBack(.notRegistered, error: nil) }
        receipt?.succeeded()
    }

    func startRefused(_ reason: CompanionSystemCallFallback, error: Error?) {
        receipt?.fellBack(reason, error: error)
    }

    func reportMuted(_ muted: Bool) {
        guard let id = callID, pendingStart == nil, muted != systemMuted else { return }
        systemMuted = muted
        let transaction = CXTransaction(action: CXSetMutedCallAction(call: id, muted: muted))
        let requester = requester
        Task { [weak self] in
            do { try await requester.request(transaction) } catch {
                // The app's mute already applies to the mic; let a later change try again.
                guard let self, self.callID == id, self.systemMuted == muted else { return }
                self.systemMuted = !muted
            }
        }
    }

    func requestResume() {
        guard let id = callID, pendingStart == nil else { return }
        let transaction = CXTransaction(action: CXSetHeldCallAction(call: id, onHold: false))
        let requester = requester
        // Refused (for example, another call still holds the audio): the call stays on hold.
        Task { try? await requester.request(transaction) }
    }

    func callEnded(_ outcome: CompanionVoicePhase) {
        // Ended before it connected: the receipt keeps how far the start got.
        receipt?.fellBack(.cancelled, error: nil)
        guard let id = callID else { return }
        callID = nil
        resolveStart(id, started: false)
        endingIDs.insert(id)
        switch outcome {
        case .ended(.hangup), .ended(.stoppedOnPhone):
            // Ended on this phone: the system's End transaction; if the system refuses it, report the end instead.
            let transaction = CXTransaction(action: CXEndCallAction(call: id))
            let requester = requester, provider = provider
            Task { [weak self] in
                do { try await requester.request(transaction) } catch {
                    provider.reportCall(id, endedAt: nil, reason: .remoteEnded)
                }
                self?.endingIDs.remove(id)
            }
        default:
            endingIDs.remove(id)
            provider.reportCall(id, endedAt: nil, reason: Self.endedReason(outcome))
        }
    }

    static func endedReason(_ outcome: CompanionVoicePhase) -> CXCallEndedReason {
        switch outcome {
        case .failed, .ended(.lostConnection), .ended(.providerError): .failed
        default: .remoteEnded
        }
    }

    // MARK: System → app

    /// One provider action. Returns whether to fulfil (true) or fail (false) it.
    func handle(_ action: CXCallAction) -> Bool {
        switch action {
        case let start as CXStartCallAction:
            guard let pending = pendingStart, pending.id == start.callUUID else { return false }
            receipt?.reached(.startAction)
            let prepared = onAction?(.prepareAudio) ?? false
            if prepared { receipt?.reached(.audioPrepared); receipt?.reached(.fulfilled) }
            resolveStart(start.callUUID, started: prepared)
            return prepared
        case let mute as CXSetMutedCallAction:
            guard mute.callUUID == callID else { return false }
            systemMuted = mute.isMuted
            return onAction?(.setMuted(mute.isMuted)) ?? false
        case let hold as CXSetHeldCallAction:
            guard hold.callUUID == callID else { return false }
            return onAction?(.setHeld(hold.isOnHold)) ?? false
        case let end as CXEndCallAction:
            if endingIDs.remove(end.callUUID) != nil { return true }
            guard end.callUUID == callID else { return true }
            // The system's End (lock screen, car, End & Accept): the app's one hang-up path.
            receipt?.fellBack(.cancelled, error: nil)
            callID = nil
            resolveStart(end.callUUID, started: false)
            _ = onAction?(.end)
            return true
        default:
            return false
        }
    }

    func audioSessionActivated() {
        if callID != nil { receipt?.reached(.didActivate) }
        _ = onAction?(.audioActivated)
    }
    func audioSessionDeactivated() { _ = onAction?(.audioDeactivated) }

    /// The system dropped every call (for example, its call service restarted): the call ends like a system End.
    func providerDidReset() {
        endingIDs.removeAll()
        receipt?.fellBack(.reset, error: nil)
        guard let id = callID else { return }
        callID = nil
        resolveStart(id, started: false)
        _ = onAction?(.end)
    }

    private func resolveStart(_ id: UUID, started: Bool) {
        guard let pending = pendingStart, pending.id == id else { return }
        pendingStart = nil
        pending.timeout?.cancel()
        pending.continuation.resume(returning: started)
    }

    /// `CXProvider` calls its delegate on the main queue (`setDelegate(_:queue: nil)`).
    nonisolated private final class ProviderDelegate: NSObject, CXProviderDelegate, @unchecked Sendable {
        nonisolated deinit {}
        @MainActor weak var owner: CompanionCallKitVoiceCall?

        func providerDidReset(_ provider: CXProvider) {
            MainActor.assumeIsolated { owner?.providerDidReset() }
        }
        func provider(_ provider: CXProvider, perform action: CXStartCallAction) { perform(action) }
        func provider(_ provider: CXProvider, perform action: CXEndCallAction) { perform(action) }
        func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) { perform(action) }
        func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) { perform(action) }
        func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
            MainActor.assumeIsolated { owner?.audioSessionActivated() }
        }
        func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
            MainActor.assumeIsolated { owner?.audioSessionDeactivated() }
        }

        private func perform(_ action: CXCallAction) {
            let handled = MainActor.assumeIsolated { owner?.handle(action) ?? false }
            if handled { action.fulfill() } else { action.fail() }
        }
    }
}

/// The app's one `CXProvider`, made on the first call (not at launch).
@MainActor final class CompanionLiveCallKitProvider: CompanionCallKitProviding {
    nonisolated deinit {}
    /// `CXProvider` holds its delegate weakly; the adapter owns it.
    private weak var delegate: (any CXProviderDelegate)?
    private lazy var provider: CXProvider = {
        let provider = CXProvider(configuration: CompanionCallKitVoiceCall.makeConfiguration())
        provider.setDelegate(delegate, queue: nil)
        return provider
    }()

    func setDelegate(_ delegate: any CXProviderDelegate) { self.delegate = delegate }
    func prepare() { _ = provider }
    func reportOutgoingCall(_ id: UUID, startedConnectingAt date: Date?) {
        provider.reportOutgoingCall(with: id, startedConnectingAt: date)
    }
    func reportOutgoingCall(_ id: UUID, connectedAt date: Date?) { provider.reportOutgoingCall(with: id, connectedAt: date) }
    func reportCall(_ id: UUID, updated update: CXCallUpdate) { provider.reportCall(with: id, updated: update) }
    func reportCall(_ id: UUID, endedAt date: Date?, reason: CXCallEndedReason) {
        provider.reportCall(with: id, endedAt: date, reason: reason)
    }
}

@MainActor final class CompanionLiveCallKitRequester: CompanionCallKitRequesting {
    nonisolated deinit {}
    private let controller = CXCallController(queue: .main)

    func request(_ transaction: CXTransaction) async throws {
        let controller = controller
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            controller.request(transaction) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }
}
