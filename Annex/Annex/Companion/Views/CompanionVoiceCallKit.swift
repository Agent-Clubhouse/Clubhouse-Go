import AVFoundation
import CallKit
import Foundation
import UIKit

// System call UI for OUTGOING voice calls (#1040): lock screen, Dynamic Island, car and Control Center show the call
// with Mute, Hold and End, kept in sync with the in-app call. No incoming calls, PushKit or VoIP push.
// No entitlement, capability or PushKit. UIBackgroundModes is `audio` plus `voip`: without `voip` the system refuses the
// start transaction with CXErrorCodeRequestTransactionError.unentitled (#1073). `audio` stays for the call's media.
//
// Identity: the system UI names who the person is talking to (the agent's display name, as the chat header shows
// it; on a group call, the others present too: `CompanionVoiceCallIdentity`). It is updated when that changes. No
// computer, person, device or id ever reaches CallKit, and calls never appear in Recents.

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

/// Seam over `CXCallObserver`: the system's own list of calls, and a callback whenever it changes.
@MainActor protocol CompanionSystemCallListing: AnyObject {
    /// Called on the main actor after every change to the system's call list.
    var onChange: (@MainActor () -> Void)? { get set }
    func listsOutgoingCall(_ id: UUID) -> Bool
}

/// The live system call list. Made and subscribed when the call UI is made, before any start is requested, so a
/// change the system delivers while the start is in flight is never missed.
@MainActor final class CompanionLiveSystemCallList: NSObject, CompanionSystemCallListing, CXCallObserverDelegate {
    // ARC-only teardown; the shared call UI keeps one for the app. See docs/isolated-deinit.md.
    nonisolated deinit {}

    var onChange: (@MainActor () -> Void)?
    private let observer = CXCallObserver()

    override init() {
        super.init()
        observer.setDelegate(self, queue: .main)
    }

    func listsOutgoingCall(_ id: UUID) -> Bool {
        observer.calls.contains { $0.uuid == id && $0.isOutgoing && !$0.hasEnded }
    }

    nonisolated func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        MainActor.assumeIsolated { onChange?() }
    }
}

/// The system call UI for one outgoing call at a time, backed by ONE app-wide `CXProvider` (Apple requires one).
@MainActor final class CompanionCallKitVoiceCall: CompanionVoiceSystemCall {
    // ARC-only teardown; the shared instance lives for the app. See docs/isolated-deinit.md.
    nonisolated deinit {}

    /// What the system call UI shows before the call names anyone (and if the name is blank).
    static let displayName = CompanionVoiceCallIdentity.fallbackName
    /// How long a start may wait for the system before the call falls back to the in-app path.
    static let startTimeout: Duration = .seconds(5)

    static func makeConfiguration() -> CXProviderConfiguration {
        let configuration = CXProviderConfiguration()
        configuration.includesCallsInRecents = false
        configuration.supportsVideo = false
        configuration.maximumCallGroups = 1
        configuration.maximumCallsPerCallGroup = 1
        configuration.supportedHandleTypes = [.generic]
        configuration.iconTemplateImageData = makeIconTemplate()
        return configuration
    }

    /// The SF Symbol for the system call UI's button back to the app: the same waveform the voice UI uses.
    static let iconSymbolName = "waveform"
    /// CallKit's icon is a 40-point square; only its alpha is used, as a white mask (`iconTemplateImageData`).
    static let iconSide: CGFloat = 40

    /// The icon as PNG data: the symbol drawn opaque on a clear 40-point square (@3x). Nil if the symbol is missing.
    static func makeIconTemplate() -> Data? {
        let symbol = UIImage.SymbolConfiguration(pointSize: iconSide * 0.6, weight: .semibold)
        guard let image = UIImage(systemName: iconSymbolName, withConfiguration: symbol)?
            .withTintColor(.black, renderingMode: .alwaysOriginal) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.opaque = false
        let side = iconSide
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
        return renderer.pngData { _ in
            let fit = min(1, (side * 0.8) / max(image.size.width, image.size.height))
            let size = CGSize(width: image.size.width * fit, height: image.size.height * fit)
            image.draw(in: CGRect(x: (side - size.width) / 2, y: (side - size.height) / 2, width: size.width, height: size.height))
        }
    }

    static func makeHandle(_ name: String = displayName) -> CXHandle { CXHandle(type: .generic, value: name) }

    static func makeCallUpdate(_ name: String = displayName) -> CXCallUpdate {
        let update = CXCallUpdate()
        update.remoteHandle = makeHandle(name)
        update.localizedCallerName = name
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
    /// The name the system call UI shows; the last one reported for the live call.
    private(set) var callerName = CompanionCallKitVoiceCall.displayName
    /// The nonsecret start receipt for the current call (#1073), kept in the local in-memory receipt log.
    private(set) var receipt: CompanionSystemCallReceipt?
    /// The system's own call list (`CXCallObserver`), subscribed from init, before any start request.
    private let callList: any CompanionSystemCallListing
    /// How long a connected call may wait for the system's call list to show it before it counts as not registered.
    static let registrationTimeout: Duration = .seconds(2)
    private let registrationTimeout: Duration
    /// A connected call the system's list doesn't show yet: resolved by the list's next change or the deadline.
    private var registrationWait: (id: UUID, deadline: Task<Void, Never>)?

    init(provider: any CompanionCallKitProviding, requester: any CompanionCallKitRequesting,
         makeUUID: @escaping @MainActor () -> UUID = { UUID() }, startTimeout: Duration? = nil,
         callList: (any CompanionSystemCallListing)? = nil, registrationTimeout: Duration? = nil) {
        self.provider = provider
        self.requester = requester
        self.makeUUID = makeUUID
        self.startTimeout = startTimeout ?? Self.startTimeout
        self.callList = callList ?? CompanionLiveSystemCallList()
        self.registrationTimeout = registrationTimeout ?? Self.registrationTimeout
        delegate.owner = self
        provider.setDelegate(delegate)
        self.callList.onChange = { [weak self] in self?.systemCallListChanged() }
    }

    // MARK: App → system

    func startCall() async -> Bool {
        provider.prepare()
        let id = makeUUID()
        if let pending = pendingStart { pendingStart = nil; pending.timeout?.cancel(); pending.continuation.resume(returning: false) }
        cancelRegistrationWait()
        receipt?.fellBack(.cancelled)
        receipt = CompanionSystemCallReceipt()
        receipt?.reached(.requested)
        let attempt = receipt?.summary.attempt
        callID = id
        systemMuted = false
        connectedReported = false
        let action = CXStartCallAction(call: id, handle: Self.makeHandle(callerName))
        action.isVideo = false
        let transaction = CXTransaction(action: action)
        let requester = requester, timeout = startTimeout
        let started = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let deadline = Task { [weak self] in
                do { try await Task.sleep(for: timeout) } catch { return }
                guard let self, self.pendingStart?.id == id else { return }
                self.receipt?.fellBack(.timeout)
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
            // Already recorded (rejected, timed out, refused in the start action); otherwise ended. A start that a
            // newer one superseded leaves the newer receipt alone: its own was finalized when it was replaced.
            if receipt?.summary.attempt == attempt { receipt?.fellBack(.cancelled) }
            return false
        }
        // The name as it stands now: it may have changed while the system answered the start.
        provider.reportCall(id, updated: Self.makeCallUpdate(callerName))
        provider.reportOutgoingCall(id, startedConnectingAt: nil)
        return true
    }

    func reportConnected() {
        guard let callID, !connectedReported else { return }
        connectedReported = true
        provider.reportOutgoingCall(callID, connectedAt: nil)
        receipt?.reached(.connected)
        // The device evidence for #1073 was a live call with no system call: check the system's own list. Its
        // change can arrive after the connect, so wait (bounded) for the next change before calling it missing.
        if callList.listsOutgoingCall(callID) { registered(); return }
        let id = callID, timeout = registrationTimeout
        cancelRegistrationWait()
        registrationWait = (id, Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self, self.registrationWait?.id == id else { return }
            self.registrationWait = nil
            // One last look: the list may have changed without a callback reaching us yet.
            if self.callList.listsOutgoingCall(id) { self.registered() } else { self.receipt?.fellBack(.notRegistered) }
        })
    }

    /// Whether a connected call is still waiting for the system's call list (tests).
    var awaitsRegistration: Bool { registrationWait != nil }

    private func registered() {
        receipt?.reached(.registered)
        receipt?.succeeded()
    }

    private func systemCallListChanged() {
        guard let wait = registrationWait, callList.listsOutgoingCall(wait.id) else { return }
        cancelRegistrationWait()
        registered()
    }

    /// The call ends while it waits for the system's list: resolve from the list as it stands now.
    private func settleRegistrationWait() {
        guard let wait = registrationWait else { return }
        cancelRegistrationWait()
        if callList.listsOutgoingCall(wait.id) { registered() } else { receipt?.fellBack(.notRegistered) }
    }

    private func cancelRegistrationWait() {
        registrationWait?.deadline.cancel()
        registrationWait = nil
    }

    func startRefused(_ reason: CompanionSystemCallFallback, error: Error?) {
        if let error { receipt?.fellBack(reason, error: error) } else { receipt?.fellBack(reason) }
    }

    func updateCallerName(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Self.displayName : name
        guard name != callerName else { return }
        callerName = name
        // Before the start, or while the system answers it: the start's own handle and update carry it.
        guard let id = callID, pendingStart == nil else { return }
        provider.reportCall(id, updated: Self.makeCallUpdate(name))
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
        settleRegistrationWait()
        // Ended before it connected: the receipt keeps how far the start got.
        receipt?.fellBack(.cancelled)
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
            settleRegistrationWait()
            receipt?.fellBack(.cancelled)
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
        settleRegistrationWait()
        receipt?.fellBack(.reset)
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
