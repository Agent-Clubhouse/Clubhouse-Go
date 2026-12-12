import Foundation
import Observation
import os
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

// Whether to show Call for a computer's Dispatcher (#1061). The computer says so through `GET voice/catalog`;
// the phone enables Call for a fresh yes, and shows a disabled Call for an explicit provider refusal.

/// Catalog refusal reasons. Only the explicit provider reason has a user-facing presentation.
nonisolated enum CompanionVoiceHiddenReason: Equatable, Sendable {
    /// The computer's closed set of `availability.voice.reasons`.
    case providerUnsupported
    case voiceOff, callsFromDevicesOff, keyMissing, dispatcherOff, notAllowed
    /// A reason this app doesn't know. Hides like the others; its text is never kept.
    case unknownReason
    /// This phone's own judgement of the answer.
    case notEnabled, disclosureVersion, unsupported, notPaired, httpError(Int), malformed, unreachable

    init(wire: String?) {
        self = switch wire {
        case "provider_unsupported_for_paired_calls": .providerUnsupported
        case "voice_off": .voiceOff
        case "calls_from_devices_off": .callsFromDevicesOff
        case "key_missing": .keyMissing
        case "dispatcher_off": .dispatcherOff
        case "not_allowed": .notAllowed
        default: .unknownReason
        }
    }

    var logValue: String {
        switch self {
        case .providerUnsupported: "provider_unsupported_for_paired_calls"
        case .voiceOff: "voice_off"
        case .callsFromDevicesOff: "calls_from_devices_off"
        case .keyMissing: "key_missing"
        case .dispatcherOff: "dispatcher_off"
        case .notAllowed: "not_allowed"
        case .unknownReason: "unknown_reason"
        case .notEnabled: "not_enabled"
        case .disclosureVersion: "disclosure_version"
        case .unsupported: "unsupported"
        case .notPaired: "not_paired"
        case .httpError(let status): "http_\(status)"
        case .malformed: "malformed"
        case .unreachable: "unreachable"
        }
    }
}

nonisolated enum CompanionVoiceProbeVerdict: Equatable, Sendable {
    case callable
    case providerUnsupported
    case hidden([CompanionVoiceHiddenReason])
}

/// The last probe answer per computer, kept for `lifetime`. An answer counts only for the pairing it was asked on.
@MainActor @Observable final class CompanionVoiceAvailability {
    // Empty deinit avoids the isolated-deinit runtime bug; probe tasks hold this weakly.
    nonisolated deinit {}
    nonisolated static let lifetime: TimeInterval = 30

    private struct Answer {
        let binding: CompanionVoicePairingBinding
        let verdict: CompanionVoiceProbeVerdict
        let at: TimeInterval
    }
    private struct Pending {
        let id: Int
        let binding: CompanionVoicePairingBinding
        let task: Task<Void, Never>
    }

    private var answers: [String: Answer] = [:]
    /// Group calls (#5189): each host's last `availability.group`, for the pairing it was read on. Kept while that
    /// pairing lasts (not aged out with the Call answer), so a call in progress keeps its Add.
    private var groupCapabilities: [String: (binding: CompanionVoicePairingBinding, capability: CompanionGroupCallCapability?)] = [:]
    /// Bumped by `pairingChanged`; screens that show Call watch it and probe again.
    private var pairingRevisions: [String: Int] = [:]
    @ObservationIgnored private var pending: [String: Pending] = [:]
    @ObservationIgnored private var asked: Set<String> = []
    @ObservationIgnored private var requests = 0
    @ObservationIgnored private var isSuspended = false

    private let binding: @MainActor (String) -> CompanionVoicePairingBinding?
    private let fetch: @MainActor (CompanionVoicePairingBinding) async throws -> AnnexHTTPResponse
    private let clock: AnnexClock
    private let log: @MainActor (String) -> Void

    /// `binding` and `fetch` are the voice broker's own: the current pairing, and one request over its transport.
    init(binding: @escaping @MainActor (String) -> CompanionVoicePairingBinding?,
         fetch: @escaping @MainActor (CompanionVoicePairingBinding) async throws -> AnnexHTTPResponse,
         clock: AnnexClock = .live,
         log: (@MainActor (String) -> Void)? = nil) {
        self.binding = binding; self.fetch = fetch; self.clock = clock
        self.log = log ?? { Logger(subsystem: "com.Agent-Clubhouse.Go", category: "VoiceProbe").debug("\($0, privacy: .public)") }
    }

    /// Whether Call shows for this computer's Dispatcher.
    func showsCall(hostID: String, enabledLocally: Bool) -> Bool {
        guard enabledLocally, let answer = answers[hostID], answer.binding == binding(hostID) else { return false }
        return answer.verdict == .callable
    }

    func showsCallButton(hostID: String, enabledLocally: Bool) -> Bool {
        enabledLocally && (showsCall(hostID: hostID, enabledLocally: true) || callSubtitle(hostID: hostID) != nil)
    }

    func callSubtitle(hostID: String) -> String? {
        guard let answer = answers[hostID], answer.binding == binding(hostID), answer.verdict == .providerUnsupported else { return nil }
        return CompanionVoiceWire.providerUnsupportedMessage
    }

    func pairingRevision(hostID: String) -> Int { pairingRevisions[hostID, default: 0] }

    /// The host's last catalog `availability.group`, while the pairing it was read on is current. Advisory: the
    /// group routes check everything again.
    func groupCapability(hostID: String) -> CompanionGroupCallCapability? {
        guard let entry = groupCapabilities[hostID], entry.binding == binding(hostID) else { return nil }
        return entry.capability
    }

    /// A screen that offers Call opened, or the connection under it changed: ask again.
    @discardableResult
    func screenOpened(hostID: String, enabledLocally: Bool) -> Task<Void, Never>? {
        refresh(hostID: hostID, enabledLocally: enabledLocally, force: true)
    }

    /// The app's connections are going down. Until `foregrounded` nothing is asked, so cached answers stay, and a
    /// request already in flight is dropped rather than recorded as a failure.
    func suspended() {
        isSuspended = true
        pending = [:]
    }

    /// Back in the foreground with the connections resumed: ask again for every computer a screen has asked about.
    @discardableResult
    func foregrounded(enabledLocally: Bool) -> [Task<Void, Never>] {
        isSuspended = false
        return asked.sorted().compactMap { refresh(hostID: $0, enabledLocally: enabledLocally, force: true) }
    }

    /// Forgotten or its session pairing ended: nothing about this computer is kept or asked again.
    func removed(hostID: String) {
        asked.remove(hostID)
        pairingChanged(hostID: hostID)
    }

    /// Paired, re-paired or removed: forget the answer and anything in flight.
    func pairingChanged(hostID: String) {
        answers[hostID] = nil
        groupCapabilities[hostID] = nil
        pending[hostID] = nil
        pairingRevisions[hostID, default: 0] += 1
    }

    /// Asks the computer unless an answer younger than `lifetime` (or a request) already covers it and `force`
    /// is false. The request outlives the screen that asked, so leaving a chat never records a failure.
    @discardableResult
    func refresh(hostID: String, enabledLocally: Bool, force: Bool = false) -> Task<Void, Never>? {
        guard enabledLocally else { return nil }
        guard let current = binding(hostID) else {
            // Not registered yet, or a pairing is in progress: nothing to ask, and nothing to keep.
            if answers[hostID] != nil { answers[hostID] = nil }
            pending[hostID] = nil
            return nil
        }
        asked.insert(hostID)
        guard !isSuspended else { return nil }
        let age = answers[hostID].flatMap { $0.binding == current ? clock.monotonicNow() - $0.at : nil }
        if let age, age < Self.lifetime {
            if !force { return nil }
        } else if answers[hostID] != nil {
            // Too old to show while asking again.
            answers[hostID] = nil
        }
        if !force, let request = pending[hostID], request.binding == current { return request.task }
        requests += 1
        let id = requests, fetch = fetch
        let task = Task { [weak self] in
            let verdict: CompanionVoiceProbeVerdict
            // Only an answer replaces the group capability; a failed request keeps what was read.
            var group: CompanionGroupCallCapability??
            do {
                let response = try await fetch(current)
                verdict = CompanionVoiceWire.availability(from: response, disclosureVersion: CompanionVoiceController.disclosureVersion)
                group = .some(CompanionVoiceGroupWire.capability(from: response))
            } catch {
                verdict = .hidden([CompanionVoiceWire.failure(from: error) == .notPaired ? .notPaired : .unreachable])
            }
            self?.record(verdict, group: group, hostID: hostID, binding: current, request: id)
        }
        pending[hostID] = Pending(id: id, binding: current, task: task)
        return task
    }

    private func record(_ verdict: CompanionVoiceProbeVerdict, group: CompanionGroupCallCapability??, hostID: String,
                        binding asked: CompanionVoicePairingBinding, request: Int) {
        // Only the newest request counts, and only while its pairing is still current.
        guard pending[hostID]?.id == request else { return }
        pending[hostID] = nil
        guard binding(hostID) == asked else { return }
        answers[hostID] = Answer(binding: asked, verdict: verdict, at: clock.monotonicNow())
        if case .some(let read) = group { groupCapabilities[hostID] = (asked, read) }
        if case .hidden(let reasons) = verdict {
            log("Call hidden: \(reasons.map(\.logValue).joined(separator: ","))")
        }
    }
}
