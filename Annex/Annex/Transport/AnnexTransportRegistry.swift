import Foundation
import Security
import CryptoKit

/// Composition root for presentation. UI never reads bearer tokens or private
/// keys. Legacy trust-all credentials are deliberately not migrated implicitly.
public actor AnnexTransportRegistry {
    public struct Registration: Sendable {
        /// Stable across snapshot copies; a replacement transport gets a new identity.
        public let transportID = UUID()
        var invitationID: UUID? = nil
        var invitationApproved = false
        /// Opaque scope for local content permissions. Nil for unproven/session-only pairings; never a credential.
        public var contentPermissionScope: String? = nil
        /// The client identity object this registration's transport presents. Local and in memory only;
        /// compared by reference, never read out, exported or logged.
        var clientIdentity: AnnexClientIdentity? = nil
        /// Local, in-memory identity of one pairing incarnation. Pairing, restoring or adding a network
        /// member mints a new one; `relocate` (a route-only move under the same trust, identity and
        /// credential) keeps it. Never sent, persisted, logged or derived from a credential.
        public internal(set) var pairingIncarnation = UUID()
        public let host: TrustedAnnexHost
        public let alias: String
        public let transport: any AnnexTransporting

        /// True only when the local records prove this registration continues `previous`'s pairing:
        /// the same host ID, certificate pin, client identity object and pairing incarnation. Only the
        /// route may differ. Anything missing or uncertain is not a continuation (fail closed).
        public func continuesPairing(of previous: Registration) -> Bool {
            guard let clientIdentity, let previousIdentity = previous.clientIdentity else { return false }
            return host.hostID == previous.host.hostID && host.certificatePin == previous.host.certificatePin
                && clientIdentity === previousIdentity && pairingIncarnation == previous.pairingIncarnation
        }
    }
    public enum Persistence: Sendable { case sessionOnly, persistent }
    private let pairings: (any AnnexPairingStore)?
    private var busyHosts: Set<String> = [] {
        // A deferred sync kept because its host was busy is retried once the hold clears.
        didSet {
            if !deferredNetworkSyncs.isEmpty, oldValue.subtracting(busyHosts).contains(where: { deferredNetworkSyncs[$0] != nil }) {
                requestDeferredNetworkRetry()
            }
        }
    }
    private var revision = UUID()
    private let credentials: any AnnexCredentialStore
    private let sessionCredentials = MemoryAnnexCredentialStore()
    private let pairingIO: @Sendable (TrustedAnnexHost, AnnexClientIdentity) -> any AnnexIO
    private var registrations: [String: Registration] = [:]
    private var invitationConfirmations: [String: AnnexPairingConfirmation] = [:]
    /// A confirmed invitation pairing held in memory until its decision is approved.
    private struct PendingPairing: Sendable {
        let confirmation: AnnexPairingConfirmation?
        var registration: Registration
        var record: AnnexSavedPairing?
        let credential: AnnexCredential
        let persistence: Persistence
        let identity: AnnexClientIdentity
        var network: AnnexNetworkState?
        let routes: [AnnexEndpoint]
    }
    private var pendingPairings: [String: PendingPairing] = [:]
    private struct LockedPairingStoreError: Error {}
    private struct DeferredNetworkSync: Sendable {
        let incarnation: UUID
        var snapshot: AnnexNetworkSnapshot?
        var refusal: Bool
    }
    private struct QueuedNetworkSnapshot: Sendable {
        let hostID: String
        let snapshot: AnnexNetworkSnapshot
        let incarnation: UUID
        let deferWhenLocked: Bool
    }
    private var networkStates: [String: AnnexNetworkState] = [:]
    private var networkRefusals: Set<String> = []
    private var deferredNetworkSyncs: [String: DeferredNetworkSync] = [:]
    /// Bounds the in-memory union of deferred removals per host (see `boundedDeferredRemovals`).
    static let maximumDeferredRemovals = 1024
    private var deferredNetworkRetryHandler: (@Sendable () -> Void)?
    private var reapplyingDeferredNetworkSync = false
    private var deferredNetworkRetryRequested = false
    /// Pairing incarnations replaced by a re-pair; their deferred views are dropped, not folded.
    private var repairedIncarnations: [UUID] = []
    private var networkQueue: [QueuedNetworkSnapshot] = []
    private var applyingNetwork = false
    private var activeNetworkSyncs = 0
    private var networkWaiters: [CheckedContinuation<Void, Never>] = []
    private var introducingNetwork = false
    /// Introductions run in one background task (#1348); a request made while it runs is served by another pass.
    private var introductionsRequested = false
    private var introductionTaskRunning = false
    /// Set when an introduction applied a network view outside its caller, until a re-apply reports it.
    private var introductionsAppliedViews = false
    /// Computers that did not complete an introduction, and when to try them again (monotonic seconds).
    private var introductionBackoff: [String: (failures: Int, retryAt: TimeInterval)] = [:]
    private let clock: AnnexClock
    /// Hosts whose saved record a route update is reading and writing back; other changes to that record wait.
    private var routeUpdates: Set<String> = []
    /// Network-state saves in progress per host. Nothing waits for them: forgetting, re-pairing and moving
    /// interrupt them, and a route update is put off until they end.
    private var networkSaves: [String: Int] = [:]
    /// The latest routes reported during a network-state save, for the pairing they were reported by.
    private var deferredRoutes: [String: (incarnation: UUID, reported: [AnnexEndpoint])] = [:]
    private var recordWaiters: [CheckedContinuation<Void, Never>] = []
    /// The network state each host's saved record is known to hold, so an unchanged one is not loaded again.
    /// Absent whenever that is uncertain: before the first load, during a write, and after a failed write or
    /// one that overlapped another. The registry is the only writer of saved records.
    private var savedNetworks: [String: AnnexNetworkState] = [:]
    private struct RecordWrites {
        var begun = 0, inFlight = 0, overlapped = false
    }
    private var recordWrites: [String: RecordWrites] = [:]
    private var identities: [String: AnnexClientIdentity] = [:]
    /// Other addresses each desktop answers on, best first; the registration's endpoint is the current one.
    private var alternates: [String: [AnnexEndpoint]] = [:]
    /// Kept short: enough for home Wi-Fi, Tailscale and a couple of stale names.
    static let maximumRoutes = 6
    public init(credentials: any AnnexCredentialStore = MemoryAnnexCredentialStore(), pairings: (any AnnexPairingStore)? = nil) { self.credentials = credentials; self.pairings = pairings; self.clock = .live
        self.pairingIO = { PinnedAnnexIO(host: $0, clientIdentity: $1) }
    }
    // Internal injection for isolated protocol tests; production always uses pinned TLS.
    init(credentials: any AnnexCredentialStore, pairings: (any AnnexPairingStore)?,
         pairingIO: @escaping @Sendable (TrustedAnnexHost, AnnexClientIdentity) -> any AnnexIO, clock: AnnexClock = .live) {
        self.credentials = credentials; self.pairings = pairings; self.pairingIO = pairingIO; self.clock = clock
    }
    public func all() -> [Registration] {
        registrations.values.filter { $0.invitationID == nil || networkAuthorized($0.host.hostID) }.map { value in
            var value = value
            value.contentPermissionScope = Self.contentPermissionScope(host: value.host, network: networkStates[value.host.hostID])
            return value
        }
    }
    nonisolated static func contentPermissionScope(host: TrustedAnnexHost, network: AnnexNetworkState?) -> String? {
        guard let network, !network.pairing.id.isEmpty,
              let server = network.member.flatMap({ member in member.pairingId.map { AnnexNetworkPairing(id: $0, joinedAt: member.joinedAt) } }) ?? network.serverPairing,
              !server.id.isEmpty, AnnexNetworkRemoval.date(network.pairing.joinedAt) != nil, AnnexNetworkRemoval.date(server.joinedAt) != nil else { return nil }
        let fields = ["content-scope-v1", host.hostID, host.certificatePin.sha256, network.pairing.id, network.pairing.joinedAt, server.id, server.joinedAt]
        let data = Data(fields.map { "\($0.utf8.count):\($0)" }.joined().utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    public func transport(for hostID: String) -> (any AnnexTransporting)? {
        guard registrations[hostID]?.invitationID == nil || networkAuthorized(hostID) else { return nil }
        return registrations[hostID]?.transport
    }
    /// Every known address for a desktop, current first.
    public func routes(for hostID: String) -> [AnnexEndpoint] {
        guard let current = registrations[hostID]?.host.endpoint else { return [] }
        return Self.merge([current], alternates[hostID] ?? [])
    }
    private static func merge(_ lists: [AnnexEndpoint]...) -> [AnnexEndpoint] {
        var merged: [AnnexEndpoint] = []
        for route in lists.joined() where !merged.contains(where: { $0.sameAddress(as: route) }) { merged.append(route) }
        return Array(merged.prefix(maximumRoutes))
    }
    private func setAlternates(_ routes: [AnnexEndpoint], hostID: String) {
        guard let current = registrations[hostID]?.host.endpoint else { return }
        alternates[hostID] = Self.merge(routes).filter { !$0.sameAddress(as: current) }
    }

    /// This call is the explicit user-authorized pairing action. For isolated
    /// integration use MemoryAnnexCredentialStore (default); identity remains in
    /// memory and is never installed in the simulator or system trust store.
    /// `alias` is this device's own name, sent to the desktop. `label` is what this
    /// device calls the desktop; without one the desktop's reported alias is kept.
    @discardableResult
    public func pair(host: TrustedAnnexHost, pin: String, alias: String, label: String? = nil, routes: [AnnexEndpoint] = [],
                     clientIdentity: AnnexClientIdentity? = nil, persistence: Persistence = .sessionOnly,
                     confirmation: AnnexPairingConfirmation? = nil) async throws -> Registration {
        return try await AnnexTelemetry.shared.measure(.pairing) {
            try confirmation?.check(host)
            try Task.checkCancellation()
            guard !busyHosts.contains(host.hostID) else { throw AnnexTransportError.commandInFlight }
            if persistence == .persistent && pairings == nil { throw AnnexTransportError.persistenceFailed(errSecNotAvailable) }
            let approvedStates = networkStates.filter { networkAuthorized($0.key) }
            if persistence == .persistent, approvedStates[host.hostID] == nil {
                let evidence = Self.observations(in: approvedStates)
                guard evidence[host.hostID] != nil || evidence.count < AnnexNetworkObservation.maximumCount else { throw AnnexTransportError.commandTooLarge }
            }
            // A newer pairing replaces an earlier one still waiting for confirmation.
            if let previous = pendingPairings[host.hostID] {
                guard previous.confirmation?.cancel() != false else { throw AnnexTransportError.commandInFlight }
                pendingPairings.removeValue(forKey: host.hostID)
            }
            revision = UUID()
            busyHosts.insert(host.hostID)
            defer { busyHosts.remove(host.hostID) }
            // Network desktops must see the same client certificate and identity.
            // Session pairing retains the existing ephemeral identity policy.
            let memberIdentity = persistence == .persistent ? approvedStates.keys.sorted().compactMap { identities[$0] }.first : nil
            let identity = try memberIdentity ?? clientIdentity ?? AnnexClientIdentity.ephemeral()
            let keptPairing = persistence == .persistent ? approvedStates.values.first?.pairing : nil
            let io = pairingIO(host, identity)
            let temporary = MemoryAnnexCredentialStore()
            let result = try await AnnexPairingClient(host: host, clientIdentity: identity, credentials: temporary, io: io).pair(pin: pin, alias: alias, mode: persistence == .persistent ? .persistent : .session, selfPairing: keptPairing)
            try confirmation?.check(host)
            try Task.checkCancellation()
            guard let credential = await temporary.credential(for: host.hostID) else { throw AnnexTransportError.credentialMissing }
            var network = result.pairing.map { AnnexNetworkState(pairing: $0, serverPairing: result.serverPairing,
                member: nil, learned: false, removals: Self.retainedRemovals(AnnexNetworkRemoval.journal(approvedStates.values.flatMap(\.removals)), states: approvedStates,
                                                                          identities: identities, observations: Self.observations(in: approvedStates)),
                needsIntroduction: keptPairing != nil,
                observations: Self.observations(in: approvedStates)) }
            // An explicit approved pairing can establish a new certificate pin.
            network?.observations?.removeValue(forKey: host.hostID)
            if let stamp = result.serverPairing {
                network?.observations?[host.hostID] = .init(certFingerprint: host.certificatePin.sha256, pairing: stamp)
            }
            if let evidence = network?.observations {
                network?.observations = Self.bounded(evidence, knownHosts: Set(approvedStates.keys).union([host.hostID]))
            }
            let hostLabel = label.flatMap { $0.isEmpty ? nil : $0 } ?? result.alias
            let activeCredentials: any AnnexCredentialStore = persistence == .sessionOnly ? sessionCredentials : credentials
            // The transport reads its credential on use; nothing is stored for it until commit.
            let transport = AnnexTransport(host: host, credentials: activeCredentials, clientIdentity: identity, io: io)
            var registration = Registration(contentPermissionScope: Self.contentPermissionScope(host: host, network: network), clientIdentity: identity, host: host, alias: hostLabel, transport: transport)
            registration.invitationID = confirmation?.id
            let record = persistence == .persistent
                ? AnnexSavedPairing(host: host, alias: hostLabel, routes: Self.merge(routes).filter { !$0.sameAddress(as: host.endpoint) },
                                    identity: identity, credential: credential, network: network,
                                    invitation: confirmation.map { .init(id: $0.id, approved: true) })
                : nil
            let pending = PendingPairing(confirmation: confirmation, registration: registration, record: record, credential: credential,
                                         persistence: persistence, identity: identity, network: network, routes: routes)
            guard let confirmation else { return try await commit(pending) }
            // Nothing is stored or replaced until the confirmed decision is approved:
            // an existing pairing for this desktop stays intact if this one is cancelled or fails.
            try confirmation.check(host)
            try Task.checkCancellation()
            pendingPairings[host.hostID] = pending
            return registration
        }
    }
    /// Writes a pairing and makes it current. Runs with the host reserved in busyHosts.
    private func commit(_ pending: PendingPairing) async throws -> Registration {
        let host = pending.registration.host
        await waitForRouteUpdate(hostID: host.hostID)
        if pending.persistence == .persistent, let record = pending.record {
            try await storeRecord(record)
        } else {
            // Choosing session-only must not leave an older durable pairing to
            // silently reappear on the next app launch.
            try await eraseRecord(hostID: host.hostID)
            try await credentials.remove(for: host.hostID)
        }
        let activeCredentials: any AnnexCredentialStore = pending.persistence == .sessionOnly ? sessionCredentials : credentials
        try await activeCredentials.save(pending.credential, for: host.hostID)
        if let old = registrations[host.hostID] { await old.transport.disconnect() }
        var registration = pending.registration
        registration.invitationApproved = pending.confirmation != nil
        registration.contentPermissionScope = Self.contentPermissionScope(host: host, network: pending.network)
        // Every per-host value changes together, before any suspension, so no
        // reader can pair the new network state with the previous registration.
        networkStates[host.hostID] = pending.network
        networkRefusals.remove(host.hostID)
        introductionBackoff.removeValue(forKey: host.hostID)
        deferredNetworkSyncs.removeValue(forKey: host.hostID)
        // A deliberate re-pair supersedes everything the old pairing deferred, including views
        // still being applied for it.
        if let old = registrations[host.hostID] { markRepaired(old.pairingIncarnation) }
        identities[host.hostID] = pending.identity
        invitationConfirmations[host.hostID] = pending.confirmation
        registrations[host.hostID] = registration
        setAlternates(pending.routes, hostID: host.hostID)
        // This desktop's pairing is saved and current. Sharing its network state with
        // the other desktops is best effort: a failed save keeps that desktop's
        // previous state in memory too, matching its saved record.
        if let network = pending.network {
            for id in Array(networkStates.keys) where id != host.hostID && networkAuthorized(id) {
                guard let previous = networkStates[id] else { continue }
                networkStates[id]?.pairing = network.pairing
                networkStates[id]?.observations = network.observations
                let shared = networkStates[id]
                do { try await saveNetworkState(for: id) }
                // Restore only if nothing else changed it meanwhile.
                catch { if networkStates[id] == shared { networkStates[id] = previous } }
            }
        }
        return registration
    }

    /// Inject an already approved identity and host at app restoration. The
    /// identity store is an application policy, separate from endpoint discovery.
    @discardableResult
    public func restore(host: TrustedAnnexHost, alias: String, clientIdentity: AnnexClientIdentity) async throws -> Registration {
        guard !busyHosts.contains(host.hostID) else { throw AnnexTransportError.commandInFlight }
        revision = UUID()
        busyHosts.insert(host.hostID)
        defer { busyHosts.remove(host.hostID) }
        if let saved = try await loadRecord(hostID: host.hostID), !saved.isApproved {
            throw AnnexTransportError.trustRequired
        }
        return try await restoreRegistration(host: host, alias: alias, clientIdentity: clientIdentity)
    }
    private func restoreRegistration(host: TrustedAnnexHost, alias: String, clientIdentity: AnnexClientIdentity, network: AnnexNetworkState? = nil) async throws -> Registration {
        guard try await credentials.credential(for: host.hostID) != nil else { throw AnnexTransportError.credentialMissing }
        if let old = registrations[host.hostID] { await old.transport.disconnect() }
        let transport = AnnexTransport(host: host, credentials: credentials, clientIdentity: clientIdentity, io: pairingIO(host, clientIdentity))
        let registration = Registration(contentPermissionScope: Self.contentPermissionScope(host: host, network: network ?? networkStates[host.hostID]), clientIdentity: clientIdentity, host: host, alias: alias, transport: transport)
        identities[host.hostID] = clientIdentity; registrations[host.hostID] = registration
        return registration
    }
    /// The paired desktop answered at a new address with its pinned certificate
    /// (see AnnexRediscovery). Identity, credential and pin stay the same; only the
    /// route changes, and a saved pairing is updated to match.
    @discardableResult
    public func relocate(hostID: String, to endpoint: AnnexEndpoint) async throws -> Registration {
        guard !busyHosts.contains(hostID) else { throw AnnexTransportError.commandInFlight }
        guard let current = registrations[hostID], let identity = identities[hostID] else { throw AnnexTransportError.credentialMissing }
        revision = UUID()
        busyHosts.insert(hostID)
        defer { busyHosts.remove(hostID) }
        await waitForRouteUpdate(hostID: hostID)
        let host = try TrustedAnnexHost(endpoint: endpoint, verifiedHostID: current.host.hostID, verifiedCertificatePin: current.host.certificatePin)
        // The old address stays known: it is the right one again back at home.
        let others = Self.merge([current.host.endpoint], alternates[hostID] ?? []).filter { !$0.sameAddress(as: endpoint) }
        if let saved = try await loadRecord(hostID: hostID) {
            try await storeRecord(AnnexSavedPairing(host: host, alias: saved.alias, routes: others, identity: saved.identity, credential: saved.credential, network: saved.network, invitation: saved.invitation))
        }
        let store: any AnnexCredentialStore = try await credentials.credential(for: hostID) != nil ? credentials : sessionCredentials
        await current.transport.disconnect()
        let transport = AnnexTransport(host: host, credentials: store, clientIdentity: identity, io: pairingIO(host, identity))
        // Same pairing, new route: the incarnation carries over. The identity is the registry's current
        // one for this host; a mismatch with `current` fails `continuesPairing`, so a call ends.
        var registration = Registration(contentPermissionScope: current.contentPermissionScope, clientIdentity: identity, host: host, alias: current.alias, transport: transport)
        registration.pairingIncarnation = current.pairingIncarnation
        registration.invitationID = current.invitationID
        registration.invitationApproved = current.invitationApproved
        registrations[hostID] = registration
        alternates[hostID] = others
        return registration
    }

    /// The connected desktop reported where else it answers. Keeps known routes, adds
    /// new ones after the desktop's own order, and saves them with a remembered pairing.
    public func learnRoutes(hostID: String, _ reported: [AnnexEndpoint]) async throws {
        try await learnRoutes(hostID: hostID, reported, deferWhenLocked: false)
    }
    /// Pairing-store persistence: the load and save run as one update of this host's record, so forgetting,
    /// re-pairing, moving or a network change either finishes first (and this stops) or runs after the save.
    /// `busyHosts` is not held: it would briefly hide the host, drop its network views and refuse a forget.
    private func learnRoutes(hostID: String, _ reported: [AnnexEndpoint], deferWhenLocked: Bool) async throws {
        await waitForRouteUpdate(hostID: hostID)
        if networkSaves[hostID] != nil {
            if let registration = registrations[hostID] { deferredRoutes[hostID] = (registration.pairingIncarnation, reported) }
            return
        }
        routeUpdates.insert(hostID)
        defer { routeUpdates.remove(hostID); resumeRecordWaiters() }
        guard let registration = registrations[hostID], !busyHosts.contains(hostID) else { return }
        let current = registration.host.endpoint
        let before = alternates[hostID] ?? []
        let after = Self.merge(reported, before).filter { !$0.sameAddress(as: current) }
        guard !after.elementsEqual(before, by: { $0.sameAddress(as: $1) }) else { return }
        func isCurrent() -> Bool {
            guard let latest = registrations[hostID] else { return false }
            return latest.pairingIncarnation == registration.pairingIncarnation && latest.host.endpoint.sameAddress(as: current)
        }
        if pairings != nil {
            let saved = try await loadPairing(hostID: hostID, deferWhenLocked: deferWhenLocked)
            // An interrupted update is learned again from the desktop's next report.
            guard isCurrent(), !busyHosts.contains(hostID) else { return }
            if let saved, saved.host.endpoint.sameAddress(as: current) {
                try await savePairing(saved.replacingRoutes(after), deferWhenLocked: deferWhenLocked)
            }
        }
        guard isCurrent() else { return }
        alternates[hostID] = after
    }
    /// Changes waiting for a route update of the same record; tests wait on it to order a race.
    var recordWaiterCount: Int { recordWaiters.count }
    private func resumeRecordWaiters() {
        let waiters = recordWaiters
        recordWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
    /// Other writes and removals of a host's saved record wait for its route update, which loads and saves
    /// without waiting for anything but the store. They never wait for a network-state save.
    private func waitForRouteUpdate(hostID: String) async {
        while routeUpdates.contains(hostID) { await withCheckedContinuation { recordWaiters.append($0) } }
    }
    /// The host's last network-state save ended: learn what was reported meanwhile. Best effort, like any
    /// report; a failure is learned again from the next one.
    private func learnDeferredRoutes(hostID: String) {
        guard let deferred = deferredRoutes.removeValue(forKey: hostID),
              registrations[hostID]?.pairingIncarnation == deferred.incarnation else { return }
        Task { try? await learnRoutes(hostID: hostID, deferred.reported) }
    }
    /// Loads only already authorized saved pairings; never generates identity or
    /// migrates legacy trust-all credentials. Caller invokes connect explicitly.
    @discardableResult
    public func restoreSaved() async throws -> [Registration] {
        return try await AnnexTelemetry.shared.measure(.restore) {
            guard pairings != nil else { return [] }
            let requestedRevision = revision
            let records = try await loadAllRecords()
            guard requestedRevision == revision else { return all() }
            // Records left unapproved by an earlier process never become trusted; remove them.
            for record in records where !record.isApproved {
                let id = record.host.hostID
                guard registrations[id] == nil, pendingPairings[id] == nil, !busyHosts.contains(id) else { continue }
                busyHosts.insert(id)
                // Best effort: a failure leaves the record ignored and retries on the next restore.
                if (try? await eraseRecord(hostID: id)) != nil { try? await credentials.remove(for: id) }
                busyHosts.remove(id)
                guard requestedRevision == revision else { return all() }
            }
            var saved = records.filter(\.isApproved)
            let journal = AnnexNetworkRemoval.journal(saved.compactMap(\.network).flatMap(\.removals))
            let ended = AnnexRemovalIndex(journal)
            let states = Dictionary(saved.compactMap { pairing in pairing.network.map { (pairing.host.hostID, $0) } }, uniquingKeysWith: { first, _ in first })
            var observations = Self.observations(in: states)
            for pairing in saved {
                Self.observeSavedState(pairing.network, hostID: pairing.host.hostID, pin: pairing.host.certificatePin.sha256, into: &observations)
            }
            // Decisions below use the whole journal; only what is saved is bounded.
            let savedJournal = Self.retainedRemovals(journal, states: states, identities: Dictionary(saved.map { ($0.host.hostID, $0.identity) }, uniquingKeysWith: { first, _ in first }),
                                                     observations: observations)
            Self.prune(&observations, endedBy: ended)
            if observations.count > AnnexNetworkObservation.maximumCount {
                // Divergent interrupted saves may have a larger union. First
                // persist every known host's winner while keeping each original
                // map/journal intact. Only then may bounded replication drop any
                // excess evidence; interruption cannot strand an old own stamp.
                for index in saved.indices where saved[index].network != nil {
                    guard requestedRevision == revision else { return all() }
                    let previous = saved[index].network
                    Self.applyObservation(observations[saved[index].host.hostID], pin: saved[index].host.certificatePin.sha256, to: &saved[index].network)
                    if saved[index].network != previous { try await storeRecord(saved[index]) }
                }
            }
            observations = Self.bounded(observations, knownHosts: Set(states.keys))
            // A previous process may have stopped after copying the journal to
            // only some items. Spread it before deleting any ended pairing.
            for index in saved.indices where saved[index].network != nil {
                guard requestedRevision == revision else { return all() }
                let previous = saved[index].network
                saved[index].network?.removals = savedJournal
                saved[index].network?.observations = observations
                Self.applyObservation(observations[saved[index].host.hostID], pin: saved[index].host.certificatePin.sha256, to: &saved[index].network)
                if saved[index].network != previous {
                    try await storeRecord(saved[index])
                }
            }
            for pairing in saved where registrations[pairing.host.hostID] == nil {
                guard requestedRevision == revision else { break }
                guard !busyHosts.contains(pairing.host.hostID) else { continue }
                if let network = pairing.network {
                    let phone = try pairing.identity.fingerprint
                    let serverID = network.member?.pairingId ?? network.serverPairing?.id
                    let serverJoin = network.member?.joinedAt ?? network.serverPairing?.joinedAt
                    if ended.ends(phone, pairingID: network.pairing.id, joinedAt: network.pairing.joinedAt) ||
                        serverJoin.map({ ended.ends(pairing.host.hostID, pairingID: serverID, joinedAt: $0) }) == true {
                        try await eraseRecord(hostID: pairing.host.hostID)
                        continue
                    }
                }
                busyHosts.insert(pairing.host.hostID)
                do {
                    try await credentials.save(pairing.credential, for: pairing.host.hostID)
                    _ = try await restoreRegistration(host: pairing.host, alias: pairing.alias, clientIdentity: pairing.identity, network: pairing.network)
                    networkStates[pairing.host.hostID] = pairing.network
                    setAlternates(pairing.routes, hostID: pairing.host.hostID)
                    busyHosts.remove(pairing.host.hostID)
                } catch { busyHosts.remove(pairing.host.hostID); throw error }
            }
            return all()

        }
    }
    public func remove(hostID: String) async throws {
        return try await AnnexTelemetry.shared.measure(.forget) {
            guard !busyHosts.contains(hostID) else { throw AnnexTransportError.commandInFlight }
            revision = UUID()
            busyHosts.insert(hostID)
            defer { busyHosts.remove(hostID) }
            try await removeRegistration(hostID: hostID, reserved: true)

        }
    }
    /// Explicit online self-revocation. Failure preserves local material.
    public func revokeSessionAndRemove(hostID: String) async throws {
        guard !busyHosts.contains(hostID) else { throw AnnexTransportError.commandInFlight }
        guard let registration = registrations[hostID] else { throw AnnexTransportError.credentialMissing }
        revision = UUID()
        busyHosts.insert(hostID)
        defer { busyHosts.remove(hostID) }
        try await registration.transport.revokeSessionPairing()
        try await removeRegistration(hostID: hostID, reserved: true)
    }
    /// Stores and activates a decision already completed by the current app-owned presentation.
    @discardableResult
    public func approveInvitationPairing(hostID: String, confirmation: AnnexPairingConfirmation) async throws -> Registration {
        guard let pending = pendingPairings[hostID], pending.confirmation === confirmation else { throw AnnexTransportError.trustRequired }
        try confirmation.check(pending.registration.host, introduction: true)
        guard !busyHosts.contains(hostID) else { throw AnnexTransportError.commandInFlight }
        revision = UUID()
        busyHosts.insert(hostID)
        defer { busyHosts.remove(hostID) }
        pendingPairings.removeValue(forKey: hostID)
        return try await commit(pending)
    }
    /// Drops an unconfirmed pairing. Nothing was stored for it, so any earlier pairing is untouched.
    public func cancelInvitationPairing(hostID: String, confirmation: AnnexPairingConfirmation) async throws {
        guard confirmation.cancel(), let pending = pendingPairings[hostID], pending.confirmation === confirmation else { return }
        pendingPairings.removeValue(forKey: hostID)
        await pending.registration.transport.disconnect()
    }
    private func removeRegistration(hostID: String, reserved: Bool = false, deferWhenLocked: Bool = false) async throws {
        if !reserved {
            guard !busyHosts.contains(hostID) else { throw AnnexTransportError.commandInFlight }
            busyHosts.insert(hostID)
        }
        defer { if !reserved { busyHosts.remove(hostID) } }
        if let pending = pendingPairings[hostID], pending.confirmation?.cancel() != false {
            pendingPairings.removeValue(forKey: hostID)
            await pending.registration.transport.disconnect()
        }
        let current = registrations[hostID]
        let confirmation = invitationConfirmations[hostID]
        confirmation?.cancel()
        func owns() -> Bool {
            registrations[hostID]?.transportID == current?.transportID && invitationConfirmations[hostID] === confirmation
        }
        for id in Array(networkStates.keys) where networkStates[id]?.observations?[hostID] != nil {
            guard owns() else { throw AnnexTransportError.trustRequired }
            let previous = networkStates[id]
            networkStates[id]?.observations?.removeValue(forKey: hostID)
            let updated = networkStates[id]
            do { try await saveNetworkState(for: id, deferWhenLocked: deferWhenLocked) }
            catch {
                if networkStates[id] == updated { networkStates[id] = previous }
                throw error
            }
            guard owns() else { throw AnnexTransportError.trustRequired }
        }
        try await removePairing(hostID: hostID, deferWhenLocked: deferWhenLocked)
        guard owns() else { throw AnnexTransportError.trustRequired }
        if let current { await current.transport.disconnect() }
        guard owns() else { throw AnnexTransportError.trustRequired }
        try await credentials.remove(for: hostID)
        guard owns() else { throw AnnexTransportError.trustRequired }
        await sessionCredentials.remove(for: hostID)
        guard owns() else { throw AnnexTransportError.trustRequired }
        registrations.removeValue(forKey: hostID)
        invitationConfirmations.removeValue(forKey: hostID)
        networkStates.removeValue(forKey: hostID)
        networkRefusals.remove(hostID)
        // Its pending revocations stay with a desktop still in the network.
        if let entry = deferredNetworkSyncs.removeValue(forKey: hostID) { foldOrphanedRemovals(entry.snapshot, from: entry.incarnation) }
        identities.removeValue(forKey: hostID)
        alternates.removeValue(forKey: hostID)
        deferredRoutes.removeValue(forKey: hostID)
        introductionBackoff.removeValue(forKey: hostID)
    }

}

extension AnnexTransportRegistry {
    private static func observations(in states: [String: AnnexNetworkState]) -> [String: AnnexNetworkObservation] {
        var result: [String: AnnexNetworkObservation] = [:]
        for id in states.keys.sorted() {
            for (hostID, observation) in states[id]?.observations ?? [:] {
                result[hostID] = .winning(observation, over: result[hostID])
            }
        }
        return result
    }
    private static func observeSavedState(_ state: AnnexNetworkState?, hostID: String, pin: String,
                                          into observations: inout [String: AnnexNetworkObservation]) {
        guard let state, AnnexNetworkObservation.validHostID(hostID) else { return }
        // Supplemental evidence cannot override an already approved pin.
        if let previous = observations[hostID], previous.certFingerprint != pin { observations.removeValue(forKey: hostID) }
        let stamp = state.member.map { AnnexNetworkPairing(id: $0.pairingId ?? "", joinedAt: $0.joinedAt) } ?? state.serverPairing
        guard let stamp, let observation = AnnexNetworkObservation(certFingerprint: pin, pairing: stamp) else { return }
        observations[hostID] = .winning(observation, over: observations[hostID])
    }
    private static func bounded(_ observations: [String: AnnexNetworkObservation], knownHosts: Set<String>) -> [String: AnnexNetworkObservation] {
        let keys = observations.keys.sorted { lhs, rhs in
            if knownHosts.contains(lhs) != knownHosts.contains(rhs) { return knownHosts.contains(lhs) }
            return lhs < rhs
        }
        return Dictionary(uniqueKeysWithValues: keys.prefix(AnnexNetworkObservation.maximumCount).compactMap { id in observations[id].map { (id, $0) } })
    }
    private static func applyObservation(_ observation: AnnexNetworkObservation?, pin: String, to state: inout AnnexNetworkState?) {
        guard let observation, observation.certFingerprint == pin else { return }
        state?.serverPairing = observation.pairing
        if let member = state?.member {
            state?.member = member.keepingPairing(id: observation.pairing.id.isEmpty ? nil : observation.pairing.id, joinedAt: observation.pairing.joinedAt)
        }
    }
    private static func prune(_ observations: inout [String: AnnexNetworkObservation], endedBy ended: AnnexRemovalIndex) {
        observations = observations.filter { id, observation in !ended.ends(id, observation.pairing) }
    }
    /// What a saved record keeps of `journal` (see `AnnexNetworkRemoval.retained`). `observations` are those
    /// from before `journal` ended any; `listed` are the desktops a view being applied names.
    private static func retainedRemovals(_ journal: [AnnexNetworkRemoval], states: [String: AnnexNetworkState], identities: [String: AnnexClientIdentity],
                                         observations: [String: AnnexNetworkObservation], listed: [String] = []) -> [AnnexNetworkRemoval] {
        guard journal.count > AnnexNetworkRemoval.maximumSavedCount else { return journal }
        var held: [String: [AnnexNetworkPairing]] = [:]
        for (id, state) in states {
            let member = state.member.map { AnnexNetworkPairing(id: $0.pairingId ?? "", joinedAt: $0.joinedAt) }
            held[id, default: []] += [member, state.serverPairing, observations[id]?.pairing].compactMap { $0 }
            if let phone = try? identities[id]?.fingerprint { held[phone.lowercased(), default: []].append(state.pairing) }
        }
        return AnnexNetworkRemoval.retained(journal, held: held, known: Set(held.keys).union(observations.keys).union(listed))
    }
    private func beginNetworkSync() { activeNetworkSyncs += 1 }
    private func endNetworkSync() {
        activeNetworkSyncs -= 1
        guard activeNetworkSyncs == 0, !networkWaiters.isEmpty else { return }
        let waiters = networkWaiters
        networkWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
    private func waitForActiveNetworkSyncs() async {
        while activeNetworkSyncs > 0 {
            await withCheckedContinuation { networkWaiters.append($0) }
        }
    }
    /// Pairing-store operations are the ONLY surface recognised as Keychain-locked (-25308) during
    /// background network sync; credential-store errors always fail closed and propagate directly.
    private func loadPairing(hostID: String, deferWhenLocked: Bool) async throws -> AnnexSavedPairing? {
        do { return try await loadRecord(hostID: hostID) }
        catch AnnexTransportError.persistenceFailed(errSecInteractionNotAllowed) where deferWhenLocked {
            throw LockedPairingStoreError()
        }
    }
    private func savePairing(_ record: AnnexSavedPairing, deferWhenLocked: Bool) async throws {
        do { try await storeRecord(record) }
        catch AnnexTransportError.persistenceFailed(errSecInteractionNotAllowed) where deferWhenLocked {
            throw LockedPairingStoreError()
        }
    }
    private func removePairing(hostID: String, deferWhenLocked: Bool) async throws {
        guard pairings != nil else { return }
        await waitForRouteUpdate(hostID: hostID)
        do { try await eraseRecord(hostID: hostID) }
        catch AnnexTransportError.persistenceFailed(errSecInteractionNotAllowed) where deferWhenLocked {
            throw LockedPairingStoreError()
        }
    }
    // Every pairing-store access goes through these four, which keep `savedNetworks` accurate.
    private func loadAllRecords() async throws -> [AnnexSavedPairing] {
        guard let pairings else { return [] }
        let before = recordWrites
        let records = try await pairings.loadAll()
        for record in records { noteLoaded(record, since: before[record.host.hostID]) }
        return records
    }
    private func loadRecord(hostID: String) async throws -> AnnexSavedPairing? {
        guard let pairings else { return nil }
        let before = recordWrites[hostID]
        let record = try await pairings.load(hostID: hostID)
        if let record { noteLoaded(record, since: before) }
        return record
    }
    /// A loaded record is current only if no write of it was in progress or began meanwhile.
    private func noteLoaded(_ record: AnnexSavedPairing, since before: RecordWrites?) {
        let before = before ?? RecordWrites()
        guard before.inFlight == 0, recordWrites[record.host.hostID, default: RecordWrites()].begun == before.begun else { return }
        savedNetworks[record.host.hostID] = record.network
    }
    private func storeRecord(_ record: AnnexSavedPairing) async throws {
        guard let pairings else { return }
        let hostID = record.host.hostID
        beginRecordWrite(hostID)
        do { try await pairings.save(record) } catch { _ = endRecordWrite(hostID); throw error }
        if endRecordWrite(hostID) { savedNetworks[hostID] = record.network }
    }
    private func eraseRecord(hostID: String) async throws {
        guard let pairings else { return }
        beginRecordWrite(hostID)
        defer { _ = endRecordWrite(hostID) }
        try await pairings.remove(hostID: hostID)
    }
    private func beginRecordWrite(_ hostID: String) {
        savedNetworks.removeValue(forKey: hostID)
        var writes = recordWrites[hostID] ?? RecordWrites()
        writes.begun += 1
        writes.inFlight += 1
        if writes.inFlight > 1 { writes.overlapped = true }
        recordWrites[hostID] = writes
    }
    /// Returns whether no other write overlapped this one. Which of two overlapping writes landed last is unknown.
    private func endRecordWrite(_ hostID: String) -> Bool {
        guard var writes = recordWrites[hostID] else { return false }
        let alone = !writes.overlapped
        writes.inFlight -= 1
        if writes.inFlight == 0 { writes.overlapped = false }
        recordWrites[hostID] = writes
        return alone
    }
    private static func coalesceNetworkSnapshot(previous: AnnexNetworkSnapshot?, latest: AnnexNetworkSnapshot) -> AnnexNetworkSnapshot {
        guard let previous else { return latest }
        let removals = AnnexNetworkRemoval.unique(previous.removals.filter(\.isValid) + latest.removals)
        return AnnexNetworkSnapshot(version: latest.version, joined: latest.joined, members: latest.members, removals: removals)
    }
    private func pendingSnapshotMerged(with snapshot: AnnexNetworkSnapshot, hostID: String, incarnation: UUID) -> AnnexNetworkSnapshot {
        guard let existing = deferredNetworkSyncs[hostID] else { return snapshot }
        guard existing.incarnation == incarnation else {
            // An older pairing's view: only its revocations still apply.
            deferredNetworkSyncs.removeValue(forKey: hostID)
            guard !repairedIncarnations.contains(existing.incarnation) else { return snapshot }
            return Self.coalesceNetworkSnapshot(previous: Self.removalsOnly(Self.validRemovals(existing.snapshot?.removals ?? [])), latest: snapshot)
        }
        return Self.coalesceNetworkSnapshot(previous: existing.snapshot, latest: snapshot)
    }
    /// Takes over the revocations of an entry left by an older pairing of the same host, so
    /// replacing it never drops them. Members of the older view are not kept.
    private func mergingStaleRemovals(hostID: String, into snapshot: AnnexNetworkSnapshot?) -> AnnexNetworkSnapshot? {
        guard let stale = deferredNetworkSyncs.removeValue(forKey: hostID), !repairedIncarnations.contains(stale.incarnation) else { return snapshot }
        let removals = Self.validRemovals(stale.snapshot?.removals ?? [])
        guard !removals.isEmpty else { return snapshot }
        guard let snapshot else { return Self.removalsOnly(removals) }
        return Self.coalesceNetworkSnapshot(previous: Self.removalsOnly(removals), latest: snapshot)
    }
    /// The applied view already included the deferred one, and the host answered, so an older
    /// deferred refusal from it is stale too. Removals deferred to this host while the view was
    /// being applied (folded from another source) were not part of it and stay for another pass.
    private func clearDeferredSnapshot(hostID: String, incarnation: UUID, applied: AnnexNetworkSnapshot) {
        guard var existing = deferredNetworkSyncs[hostID], existing.incarnation == incarnation else { return }
        let appliedRemovals = Set(applied.removals)
        let remaining = Self.validRemovals(existing.snapshot?.removals ?? []).filter { !appliedRemovals.contains($0) }
        if existing.refusal, !Self.isAnswer(applied) {
            existing.snapshot = remaining.isEmpty ? nil : Self.removalsOnly(remaining)
            setDeferred(existing, for: hostID)
            requestDeferredNetworkRetry()
            return
        }
        guard !remaining.isEmpty else {
            deferredNetworkSyncs.removeValue(forKey: hostID)
            return
        }
        existing.snapshot = Self.removalsOnly(remaining)
        if Self.isAnswer(applied) { existing.refusal = false }
        setDeferred(existing, for: hostID)
        requestDeferredNetworkRetry()
    }
    private static func validRemovals(_ removals: [AnnexNetworkRemoval]) -> [AnnexNetworkRemoval] {
        AnnexNetworkRemoval.unique(removals.filter(\.isValid))
    }
    /// A desktop's own view always lists it; a view without members is only revocations folded
    /// locally, so it is not an answer from the host and leaves its refusal state alone.
    private static func isAnswer(_ snapshot: AnnexNetworkSnapshot) -> Bool { !snapshot.members.isEmpty }
    /// Carries revocations only: no member, so it can never add or update trust.
    private static func removalsOnly(_ removals: [AnnexNetworkRemoval]) -> AnnexNetworkSnapshot {
        AnnexNetworkSnapshot(version: 1, joined: true, members: [], removals: removals)
    }
    /// Keeps the in-memory union bounded. Removals that can end a pairing this phone holds or
    /// has observed (or its own leave) are kept first; the rest fill the remaining room in a
    /// stable order. Saved journals have their own bound (`AnnexNetworkRemoval.retained`).
    private func boundedDeferredRemovals(_ removals: [AnnexNetworkRemoval]) -> [AnnexNetworkRemoval] {
        guard removals.count > Self.maximumDeferredRemovals else { return removals }
        var known = Set(registrations.keys.map { $0.lowercased() })
        for state in networkStates.values { known.formUnion((state.observations ?? [:]).keys.map { $0.lowercased() }) }
        for identity in identities.values {
            if let phone = try? AnnexPairingIdentity.fingerprint(publicKeyBase64: identity.pairingIdentity.publicKeyBase64) { known.insert(phone.lowercased()) }
        }
        let actionable = removals.filter { known.contains($0.fingerprint.lowercased()) }
        let rest = removals.filter { !known.contains($0.fingerprint.lowercased()) }
            .sorted { ($0.fingerprint, $0.pairingId ?? "", $0.joinedAt ?? "", $0.removedAt) < ($1.fingerprint, $1.pairingId ?? "", $1.joinedAt ?? "", $1.removedAt) }
        return Array((actionable + rest).prefix(Self.maximumDeferredRemovals))
    }
    private func setDeferred(_ entry: DeferredNetworkSync, for hostID: String) {
        var entry = entry
        if let snapshot = entry.snapshot, snapshot.removals.count > Self.maximumDeferredRemovals {
            entry.snapshot = AnnexNetworkSnapshot(version: snapshot.version, joined: snapshot.joined, members: snapshot.members,
                                                  removals: boundedDeferredRemovals(snapshot.removals))
        }
        deferredNetworkSyncs[hostID] = entry
    }
    private func markRepaired(_ incarnation: UUID) {
        repairedIncarnations.append(incarnation)
        if repairedIncarnations.count > 64 { repairedIncarnations.removeFirst(repairedIncarnations.count - 64) }
    }
    /// A view whose source can no longer hold it (removed, or its registration replaced without a
    /// re-pair, for example by restore) keeps its valid revocations on a desktop still in this
    /// network. Removals are self-scoped by fingerprint and pairing stamp, and members are
    /// dropped, so this adds no trust. A re-pair discards the old pairing's view. After leaving
    /// the network there is no such desktop and nothing is left to revoke.
    private func foldOrphanedRemovals(_ snapshot: AnnexNetworkSnapshot?, from incarnation: UUID) {
        let removals = Self.validRemovals(snapshot?.removals ?? [])
        // Prefer a desktop that can apply them now; a busy or unapproved one keeps them until it can.
        let candidates = networkStates.keys.sorted().filter { registrations[$0] != nil }
        guard !removals.isEmpty, !repairedIncarnations.contains(incarnation),
              let target = candidates.first(where: { networkAuthorized($0) }) ?? candidates.first,
              let targetIncarnation = registrations[target]?.pairingIncarnation else { return }
        retainDeferredSync(hostID: target, incarnation: targetIncarnation, snapshot: Self.removalsOnly(removals), refusal: false)
        requestDeferredNetworkRetry()
    }
    /// Asks for another re-apply pass: inside a running re-apply it is served by that call;
    /// otherwise the app's retry handler schedules one (it re-applies only while unlocked).
    private func requestDeferredNetworkRetry() {
        deferredNetworkRetryRequested = true
        guard !reapplyingDeferredNetworkSync else { return }
        deferredNetworkRetryHandler?()
    }
    /// Called (on the registry's executor, without waiting) when a deferred sync should be
    /// re-applied without waiting for the next unlock or foreground.
    public func setDeferredNetworkRetryHandler(_ handler: (@Sendable () -> Void)?) {
        deferredNetworkRetryHandler = handler
    }
    /// Keeps a sync for a later retry. Only the same pairing incarnation may hold it; a host that is
    /// momentarily busy (for example relocating) keeps it, and is retried when the hold clears.
    private func retainDeferredSync(hostID: String, incarnation: UUID, snapshot: AnnexNetworkSnapshot?, refusal: Bool) {
        guard registrations[hostID]?.pairingIncarnation == incarnation, networkStates[hostID] != nil else {
            foldOrphanedRemovals(snapshot, from: incarnation)
            return
        }
        guard var existing = deferredNetworkSyncs[hostID], existing.incarnation == incarnation else {
            let merged = mergingStaleRemovals(hostID: hostID, into: snapshot)
            setDeferred(DeferredNetworkSync(incarnation: incarnation, snapshot: merged, refusal: refusal), for: hostID)
            return
        }
        if let snapshot {
            existing.snapshot = existing.snapshot.map { Self.coalesceNetworkSnapshot(previous: snapshot, latest: $0) } ?? snapshot
        }
        existing.refusal = existing.refusal || refusal
        setDeferred(existing, for: hostID)
    }
    private func deferNetworkSnapshot(_ snapshot: AnnexNetworkSnapshot, from hostID: String, incarnation: UUID) {
        guard registrations[hostID]?.pairingIncarnation == incarnation, networkStates[hostID] != nil else {
            foldOrphanedRemovals(snapshot, from: incarnation)
            return
        }
        if var existing = deferredNetworkSyncs[hostID], existing.incarnation == incarnation {
            existing.snapshot = Self.coalesceNetworkSnapshot(previous: existing.snapshot, latest: snapshot)
            // The host answered with a view after its refusal, so that refusal is stale.
            if Self.isAnswer(snapshot) { existing.refusal = false }
            setDeferred(existing, for: hostID)
        } else {
            let merged = mergingStaleRemovals(hostID: hostID, into: snapshot)
            setDeferred(DeferredNetworkSync(incarnation: incarnation, snapshot: merged, refusal: false), for: hostID)
        }
    }
    private func deferNetworkRefusal(hostID: String, incarnation: UUID) {
        guard registrations[hostID]?.pairingIncarnation == incarnation, networkStates[hostID] != nil else {
            // A leave interrupted after removing the refusing desktop is kept on another desktop
            // that had also refused, so the rest of the leave is retried rather than lost.
            if let other = networkStates.keys.sorted().first(where: { registrations[$0] != nil && networkRefusals.contains($0) }),
               let otherIncarnation = registrations[other]?.pairingIncarnation {
                retainDeferredSync(hostID: other, incarnation: otherIncarnation, snapshot: nil, refusal: true)
            }
            return
        }
        if var existing = deferredNetworkSyncs[hostID], existing.incarnation == incarnation {
            existing.refusal = true
            setDeferred(existing, for: hostID)
        } else {
            let merged = mergingStaleRemovals(hostID: hostID, into: nil)
            setDeferred(DeferredNetworkSync(incarnation: incarnation, snapshot: merged, refusal: true), for: hostID)
        }
    }
    /// Locked pairing store, or any storage failure: the sync is kept so its removals are not lost.
    private static func isStorageFailure(_ error: Error) -> Bool {
        if error is LockedPairingStoreError { return true }
        if case AnnexTransportError.persistenceFailed = error { return true }
        return false
    }
    public func hasDeferredNetworkSync() -> Bool { !deferredNetworkSyncs.isEmpty }
    func deferredNetworkRemovalCount() -> Int { deferredNetworkSyncs.values.reduce(0) { $0 + ($1.snapshot?.removals.count ?? 0) } }
    /// Only views delivered through an authenticated, pinned network host can add
    /// trust. A stale view can never undo a saved removal, including after restart.
    /// When `deferWhenLocked` is true, a pairing-store `errSecInteractionNotAllowed` (-25308)
    /// is coalesced per host/pairing-incarnation (preserving all valid removals) and deferred
    /// for a re-apply on unlock/foreground. Any other storage failure is thrown, and the view is
    /// still kept for that retry. An apply interrupted by another registry operation is kept
    /// and retried too. Returns `false` when skipped, deferred or interrupted.
    @discardableResult
    public func reconcileNetwork(_ snapshot: AnnexNetworkSnapshot, from hostID: String, deferWhenLocked: Bool = false) async throws -> Bool {
        guard snapshot.version == 1, snapshot.joined,
              let incarnation = registrations[hostID]?.pairingIncarnation,
              networkStates[hostID] != nil, networkAuthorized(hostID) else { return false }
        // It answered, so a pending introduction with it is worth trying now.
        introductionBackoff.removeValue(forKey: hostID)
        networkQueue.append(QueuedNetworkSnapshot(hostID: hostID, snapshot: snapshot, incarnation: incarnation, deferWhenLocked: deferWhenLocked))
        guard !applyingNetwork else { return true }
        applyingNetwork = true
        beginNetworkSync()
        defer {
            applyingNetwork = false
            networkQueue.removeAll()
            endNetworkSync()
        }
        var anyApplied = false
        var firstError: Error?
        // Every queued view is applied or kept; one failure never discards the views queued behind it.
        while !networkQueue.isEmpty {
            let item = networkQueue.removeFirst()
            guard registrations[item.hostID]?.pairingIncarnation == item.incarnation, networkStates[item.hostID] != nil else {
                foldOrphanedRemovals(item.snapshot, from: item.incarnation)
                continue
            }
            guard networkAuthorized(item.hostID) else {
                if deferredNetworkSyncs[item.hostID] != nil || !item.snapshot.removals.isEmpty {
                    deferNetworkSnapshot(item.snapshot, from: item.hostID, incarnation: item.incarnation)
                }
                continue
            }
            let effective = pendingSnapshotMerged(with: item.snapshot, hostID: item.hostID, incarnation: item.incarnation)
            let applyRevision = revision
            do {
                if try await applyNetwork(effective, from: item.hostID, deferWhenLocked: item.deferWhenLocked) {
                    clearDeferredSnapshot(hostID: item.hostID, incarnation: item.incarnation, applied: effective)
                    anyApplied = true
                } else {
                    // Interrupted (another operation changed the registry) or not authorized:
                    // keep the whole view, including any earlier deferred one. An interruption
                    // is retried now; anything else waits for the next trigger.
                    deferNetworkSnapshot(effective, from: item.hostID, incarnation: item.incarnation)
                    if revision != applyRevision { requestDeferredNetworkRetry() }
                }
            } catch is LockedPairingStoreError {
                deferNetworkSnapshot(effective, from: item.hostID, incarnation: item.incarnation)
            } catch {
                if Self.isStorageFailure(error) {
                    deferNetworkSnapshot(effective, from: item.hostID, incarnation: item.incarnation)
                } else {
                    // The view is rejected (for example a member's pin conflicts), but its
                    // revocations, and any deferred or folded ones merged into it, still apply.
                    // Without members the retry cannot fail the same way.
                    let removals = Self.validRemovals(effective.removals)
                    if !removals.isEmpty {
                        retainDeferredSync(hostID: item.hostID, incarnation: item.incarnation, snapshot: Self.removalsOnly(removals), refusal: false)
                        requestDeferredNetworkRetry()
                    }
                }
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
        return anyApplied
    }
    /// Re-applies deferred network syncs after protected data becomes available or the app returns
    /// to the foreground. Each entry is applied exclusively. A storage failure keeps the entry for
    /// the next trigger and is thrown; it is never retried inside the same call. An entry kept
    /// because its apply was interrupted, or revocations folded from a source that was removed or
    /// replaced meanwhile, are served by another pass in the same call (bounded); anything still
    /// left asks the retry handler. A busy host keeps its entry until its hold clears.
    /// Also returns `true` once after a background introduction applied a view, so the app syncs its hosts.
    @discardableResult
    public func reapplyDeferredNetworkSync() async throws -> Bool {
        await waitForActiveNetworkSyncs()
        guard !reapplyingDeferredNetworkSync else {
            deferredNetworkRetryRequested = true
            return false
        }
        reapplyingDeferredNetworkSync = true
        var failed = true
        defer {
            reapplyingDeferredNetworkSync = false
            // A failed call already surfaced; its entries wait for the next unlock or foreground.
            if !failed, deferredNetworkRetryRequested, !deferredNetworkSyncs.isEmpty { deferredNetworkRetryHandler?() }
        }
        var processedAny = false
        var rejected: Error?
        for _ in 0..<Self.maximumDeferredReapplyPasses {
            deferredNetworkRetryRequested = false
            await waitForActiveNetworkSyncs()
            guard !deferredNetworkSyncs.isEmpty else { break }
            do {
                if try await reapplyDeferredNetworkPass() { processedAny = true }
            } catch {
                // A storage failure keeps its entries for the next trigger. A rejected view kept
                // only its revocations, which the next pass can still apply.
                if Self.isStorageFailure(error) { throw error }
                processedAny = true
                if rejected == nil { rejected = error }
            }
            guard deferredNetworkRetryRequested else { break }
        }
        if let rejected { throw rejected }
        failed = false
        if introductionsAppliedViews { introductionsAppliedViews = false; processedAny = true }
        return processedAny
    }
    static let maximumDeferredReapplyPasses = 4
    private func reapplyDeferredNetworkPass() async throws -> Bool {
        let pending = deferredNetworkSyncs
        deferredNetworkSyncs.removeAll()
        var processedAny = false
        var firstError: Error?
        for hostID in pending.keys.sorted() {
            guard let entry = pending[hostID] else { continue }
            // Lead the sync so this entry is never queued behind, and discarded with, another one.
            await waitForActiveNetworkSyncs()
            guard registrations[hostID]?.pairingIncarnation == entry.incarnation, networkStates[hostID] != nil else {
                // Removed (possibly by an earlier entry in this pass) or replaced: its members no
                // longer apply, but its revocations do.
                foldOrphanedRemovals(entry.snapshot, from: entry.incarnation)
                continue
            }
            guard networkAuthorized(hostID) else {
                retainDeferredSync(hostID: hostID, incarnation: entry.incarnation, snapshot: entry.snapshot, refusal: entry.refusal)
                continue
            }
            processedAny = true
            if let snapshot = entry.snapshot {
                do {
                    _ = try await reconcileNetwork(snapshot, from: hostID, deferWhenLocked: false)
                } catch {
                    firstError = Self.surfaced(firstError, error)
                }
            }
            if entry.refusal {
                await waitForActiveNetworkSyncs()
                guard registrations[hostID]?.pairingIncarnation == entry.incarnation, networkStates[hostID] != nil else { continue }
                guard networkAuthorized(hostID) else {
                    retainDeferredSync(hostID: hostID, incarnation: entry.incarnation, snapshot: nil, refusal: true)
                    continue
                }
                do {
                    _ = try await networkPeerNotPaired(hostID: hostID, deferWhenLocked: false)
                } catch {
                    firstError = Self.surfaced(firstError, error)
                }
            }
        }
        if let firstError { throw firstError }
        return processedAny
    }
    /// The first error, except that a storage failure wins so the call stops for the next trigger.
    private static func surfaced(_ current: Error?, _ error: Error) -> Error {
        guard let current else { return error }
        return isStorageFailure(error) && !isStorageFailure(current) ? error : current
    }

    private func applyNetwork(_ view: AnnexNetworkSnapshot, from source: String, deferWhenLocked: Bool) async throws -> Bool {
        guard networkAuthorized(source), let own = networkStates[source], let identity = identities[source] else { return false }
        let networkRevision = revision
        // One malformed tombstone cannot suppress another valid revocation.
        let removals = view.removals.filter(\.isValid)
        let phone = try AnnexPairingIdentity.fingerprint(publicKeyBase64: identity.pairingIdentity.publicKeyBase64)
        // Leaving takes nothing else from this view (#3107), especially new hosts.
        if removals.contains(where: { $0.fingerprint.lowercased() == phone && $0.ends(pairingID: own.pairing.id, joinedAt: own.pairing.joinedAt) }) {
            try await forgetNetwork(deferWhenLocked: deferWhenLocked)
            return true
        }
        if Self.isAnswer(view) { networkRefusals.remove(source) }
        // Only approved desktops that no other operation holds contribute evidence or receive the merged result.
        let approved = Set(authorizedNetworkStates().keys)
        // This view is judged by the whole journal; only what is saved is bounded (`savedJournal`).
        let journal = AnnexNetworkRemoval.journal(authorizedNetworkStates().values.flatMap(\.removals) + removals)
        let ended = AnnexRemovalIndex(journal)
        var observations = Self.observations(in: authorizedNetworkStates())
        for (id, state) in authorizedNetworkStates() {
            if let pin = registrations[id]?.host.certificatePin.sha256 {
                Self.observeSavedState(state, hostID: id, pin: pin, into: &observations)
            }
        }
        let previousObservations = observations
        // Ended unknown epochs cannot pin a future legitimate certificate.
        Self.prune(&observations, endedBy: ended)
        // Resolve each desktop's generation from the whole view before deleting
        // anything. A later pairing beats an old tombstone, even for the sender.
        var members: [String: AnnexNetworkMember] = [:]
        for member in view.members where member.kind == "desktop" {
            let id = member.fingerprint.lowercased()
            guard !ended.ends(id, pairingID: member.pairingId, joinedAt: member.joinedAt) else { continue }
            let state = networkStates[id]
            if let existing = registrations[id] {
                // Another member cannot upgrade one-to-one trust or replace a pin.
                guard state != nil else { continue }
                guard (try? AnnexCertificatePin(sha256: member.certFingerprint)) == existing.host.certificatePin else {
                    throw AnnexTransportError.identityMismatch
                }
            }
            guard AnnexNetworkObservation.validHostID(id), member.pairingId != "", member.hasValidRouteHints,
                  let pin = try? member.validatedCertificatePin(),
                  let candidate = AnnexNetworkObservation(certFingerprint: pin.sha256, pairing: .init(id: member.pairingId ?? "", joinedAt: member.joinedAt)) else { continue }
            if let previous = observations[id], previous.certFingerprint != pin.sha256 { continue }
            // Refuse only new unknown trust when full. Known generations and
            // removals continue to advance, even in an oversized incoming view.
            if state == nil, observations[id] == nil, observations.count >= AnnexNetworkObservation.maximumCount { continue }
            let winning = AnnexNetworkObservation.winning(candidate, over: observations[id])
            observations[id] = winning
            members[id] = member.keepingPairing(id: winning.pairing.id.isEmpty ? nil : winning.pairing.id, joinedAt: winning.pairing.joinedAt)
        }
        // Use the winning self stamp: a legitimately rejoined pinned sender P2
        // makes its P1 removal stale, exactly as for every other known desktop.
        let sourceStamp = observations[source]?.pairing ?? previousObservations[source]?.pairing ??
            own.member.map { AnnexNetworkPairing(id: $0.pairingId ?? "", joinedAt: $0.joinedAt) } ?? own.serverPairing
        if let stamp = sourceStamp, ended.ends(source, stamp) {
            // A removed source can update known desktops, but cannot establish
            // even addressless ordering trust for a previously unknown desktop.
            for id in members.keys.sorted() where networkStates[id] == nil {
                observations[id] = previousObservations[id]
                members.removeValue(forKey: id)
            }
        }
        Self.prune(&observations, endedBy: ended)
        if observations.count > AnnexNetworkObservation.maximumCount {
            // As in restoration, protect every own stamp before reducing a
            // divergent union. Keep old journals/maps until this phase completes.
            for id in approved.sorted() where networkStates[id] != nil && networkAuthorized(id) {
                let previous = networkStates[id]
                Self.applyObservation(observations[id], pin: registrations[id]?.host.certificatePin.sha256 ?? "", to: &networkStates[id])
                let updated = networkStates[id]
                do { try await saveNetworkState(for: id, deferWhenLocked: deferWhenLocked) }
                catch {
                    if networkStates[id] == updated { networkStates[id] = previous }
                    throw error
                }
                guard networkRevision == revision else { return false }
            }
        }
        observations = Self.bounded(observations, knownHosts: approved)
        members = members.filter { approved.contains($0.key) || observations[$0.key] != nil }
        let savedJournal = Self.retainedRemovals(journal, states: networkStates, identities: identities, observations: previousObservations,
                                                 listed: view.members.map { $0.fingerprint.lowercased() })
        // Save the winning stamp and journal together before deleting anything.
        // An interrupted write must not restore the old generation with its tombstone.
        for id in approved.sorted() where networkStates[id] != nil && networkAuthorized(id) {
            let previous = networkStates[id]
            if let member = members[id] {
                networkStates[id]?.member = member
                if let pairingID = member.pairingId {
                    networkStates[id]?.serverPairing = .init(id: pairingID, joinedAt: member.joinedAt)
                }
            }
            networkStates[id]?.removals = savedJournal
            networkStates[id]?.observations = observations
            Self.applyObservation(observations[id], pin: registrations[id]?.host.certificatePin.sha256 ?? "", to: &networkStates[id])
            let updated = networkStates[id]
            do { try await saveNetworkState(for: id, deferWhenLocked: deferWhenLocked) }
            catch {
                if networkStates[id] == updated { networkStates[id] = previous }
                throw error
            }
            guard networkRevision == revision else { return false }
        }
        for id in Array(networkStates.keys) where networkAuthorized(id) {
            guard let state = networkStates[id] else { continue }
            let stamp = (members[id] ?? state.member).map { AnnexNetworkPairing(id: $0.pairingId ?? "", joinedAt: $0.joinedAt) } ?? state.serverPairing
            if let stamp, ended.ends(id, stamp) {
                try await removeRegistration(hostID: id, deferWhenLocked: deferWhenLocked)
                guard networkRevision == revision else { return false }
            }
        }
        for id in members.keys.sorted() {
            guard networkRevision == revision else { return false }
            guard let member = members[id] else { continue }
            if registrations[id] != nil {
                try await learnRoutes(hostID: id, member.endpoints, deferWhenLocked: deferWhenLocked)
                continue
            }
            // Another operation owns this desktop (pairing, restoring or waiting for confirmation).
            guard !busyHosts.contains(id), pendingPairings[id] == nil else { continue }
            // A view can finish removing its sender and updating known members,
            // but that removed sender no longer vouches for new desktop trust.
            guard networkStates[source] != nil else { continue }
            // Malformed records are ignored individually; never create an
            // unpinned transport, even when an authenticated member supplied it.
            guard let host = try? member.trustedHost() else { continue }
            let credential = try AnnexCredential(bearerToken: "mtls-network-member")
            let state = AnnexNetworkState(pairing: own.pairing, serverPairing: member.pairingId.map { .init(id: $0, joinedAt: member.joinedAt) },
                                          member: member, learned: true, removals: savedJournal, needsIntroduction: false, observations: observations)
            try await savePairing(AnnexSavedPairing(host: host, alias: member.name, routes: member.endpoints,
                                                    identity: identity, credential: credential, network: state),
                                  deferWhenLocked: deferWhenLocked)
            guard networkRevision == revision else {
                try await removePairing(hostID: id, deferWhenLocked: deferWhenLocked)
                return false
            }
            try await credentials.save(credential, for: id)
            guard networkRevision == revision else {
                try await removePairing(hostID: id, deferWhenLocked: deferWhenLocked)
                try await credentials.remove(for: id)
                return false
            }
            let transport = AnnexTransport(host: host, credentials: credentials, clientIdentity: identity, io: pairingIO(host, identity))
            registrations[id] = Registration(clientIdentity: identity, host: host, alias: member.name, transport: transport)
            identities[id] = identity
            networkStates[id] = state
            setAlternates(member.endpoints, hostID: id)
        }
        return networkRevision == revision
    }

    /// Saves only for a desktop no other operation holds, checked before and after loading,
    /// so a concurrent removal or replacement can't have its record written back.
    private func saveNetworkState(for hostID: String, deferWhenLocked: Bool = false) async throws {
        await waitForRouteUpdate(hostID: hostID)
        // Already saved: nothing to load, decode or write.
        if let state = networkStates[hostID], savedNetworks[hostID] == state { return }
        networkSaves[hostID, default: 0] += 1
        defer {
            networkSaves[hostID] = networkSaves[hostID].flatMap { $0 > 1 ? $0 - 1 : nil }
            if networkSaves[hostID] == nil { learnDeferredRoutes(hostID: hostID) }
        }
        let requestedRevision = revision
        guard networkAuthorized(hostID), pairings != nil,
              let saved = try await loadPairing(hostID: hostID, deferWhenLocked: deferWhenLocked),
              requestedRevision == revision, networkAuthorized(hostID), let state = networkStates[hostID] else { return }
        var updated = saved
        updated.network = state
        if updated.network != saved.network { try await savePairing(updated, deferWhenLocked: deferWhenLocked) }
    }

    private func forgetNetwork(deferWhenLocked: Bool = false) async throws {
        revision = UUID()
        // A pairing waiting for confirmation that joins this network is cancelled; one
        // already confirmed keeps its desktop pairing without the network.
        // Every change to pendingPairings happens here without suspending; transports close afterwards.
        let pairingsLeft = networkStates.values.map(\.pairing)
        var dropped: [any AnnexTransporting] = []
        for (id, pending) in pendingPairings {
            guard let network = pending.network, pairingsLeft.contains(network.pairing) || network.needsIntroduction else { continue }
            if pending.confirmation?.cancel() != false {
                pendingPairings.removeValue(forKey: id)
                dropped.append(pending.registration.transport)
            } else {
                var stripped = pending
                stripped.network = nil
                stripped.record?.network = nil
                stripped.registration.contentPermissionScope = nil
                pendingPairings[id] = stripped
            }
        }
        for transport in dropped { await transport.disconnect() }
        // Persist a local leave marker first, so interruption partway through
        // erasing several Keychain items cannot restore the rest on launch.
        for id in Array(networkStates.keys) {
            guard let state = networkStates[id], let identity = identities[id] else { continue }
            let marker = AnnexNetworkRemoval(fingerprint: try identity.fingerprint, removedAt: state.pairing.joinedAt,
                                             pairingId: state.pairing.id, joinedAt: state.pairing.joinedAt)
            let previous = networkStates[id]
            if !state.removals.contains(marker) {
                // The marker ends this phone's own pairing, so the bound always keeps it.
                networkStates[id]?.removals = Self.retainedRemovals(state.removals + [marker], states: [id: state], identities: identities,
                                                                    observations: state.observations ?? [:])
            }
            let updated = networkStates[id]
            do { try await saveNetworkState(for: id, deferWhenLocked: deferWhenLocked) }
            catch {
                if networkStates[id] == updated { networkStates[id] = previous }
                throw error
            }
        }
        for id in Array(networkStates.keys) { try await removeRegistration(hostID: id, deferWhenLocked: deferWhenLocked) }
        networkQueue.removeAll()
        deferredNetworkSyncs.removeAll()
    }

    /// A refusal is conclusive only when every network desktop refuses. An
    /// unreachable/offline desktop is never counted as a refusal.
    @discardableResult
    public func networkPeerNotPaired(hostID: String, deferWhenLocked: Bool = false) async throws -> Bool {
        // Pending, unapproved or busy desktops neither refuse nor hold the network open.
        guard let incarnation = registrations[hostID]?.pairingIncarnation,
              networkStates[hostID] != nil, networkAuthorized(hostID) else { return false }
        beginNetworkSync()
        defer { endNetworkSync() }
        networkRefusals.insert(hostID)
        let members = approvedNetworkStates().keys
        // Leave only when no approved desktop is held by another operation; a later refusal retries.
        if Set(members).isSubset(of: networkRefusals), members.allSatisfy(networkAuthorized) {
            do {
                try await forgetNetwork(deferWhenLocked: deferWhenLocked)
                return true
            } catch is LockedPairingStoreError {
                deferNetworkRefusal(hostID: hostID, incarnation: incarnation)
                return false
            } catch {
                // Surfaced, and kept so the leave is retried rather than lost.
                if Self.isStorageFailure(error) { deferNetworkRefusal(hostID: hostID, incarnation: incarnation) }
                throw error
            }
        }
        return true
    }

    /// An approved registration, regardless of whether it is momentarily busy.
    private func approvedNetworkHost(_ hostID: String) -> Bool {
        guard let registration = registrations[hostID] else { return false }
        guard let decisionID = registration.invitationID else { return true }
        return registration.invitationApproved && invitationConfirmations[hostID]?.id == decisionID
    }
    private func approvedNetworkStates() -> [String: AnnexNetworkState] {
        networkStates.filter { approvedNetworkHost($0.key) }
    }
    private func authorizedNetworkStates() -> [String: AnnexNetworkState] {
        networkStates.filter { networkAuthorized($0.key) }
    }
    private func networkAuthorized(_ hostID: String) -> Bool {
        guard !busyHosts.contains(hostID), let registration = registrations[hostID] else { return false }
        guard let decisionID = registration.invitationID else { return true }
        guard registration.invitationApproved, let confirmation = invitationConfirmations[hostID], confirmation.id == decisionID else { return false }
        return (try? confirmation.check(registration.host, introduction: true)) != nil
    }
    private func networkRequest(hostID: String, members: [AnnexNetworkMember]? = nil, introduction: [String] = []) async throws -> AnnexNetworkSnapshot? {
        guard let registration = registrations[hostID], let identity = identities[hostID], networkStates[hostID] != nil else {
            throw AnnexTransportError.credentialMissing
        }
        var path = ["api", "v1", "mobile", "network"]
        if members != nil { path.append("members") }
        var request = URLRequest(url: try registration.host.endpoint.url(path: path))
        request.timeoutInterval = Self.introductionTimeout
        request.setValue(AnnexClientInfo.currentHeader(), forHTTPHeaderField: AnnexClientInfo.headerName)
        if let members {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            struct Body: Encodable { let members: [AnnexNetworkMember] }
            request.httpBody = try JSONEncoder().encode(Body(members: members))
            guard request.httpBody!.count <= 512 * 1024 else { throw AnnexTransportError.commandTooLarge }
        }
        // Authentication on these routes is the pinned client certificate. No
        // source desktop's bearer token is ever sent to another desktop.
        guard networkAuthorized(hostID), introduction.allSatisfy(networkAuthorized) else { throw AnnexTransportError.trustRequired }
        let response = try await pairingIO(registration.host, identity).perform(request)
        guard registrations[hostID]?.transportID == registration.transportID, networkAuthorized(hostID), introduction.allSatisfy(networkAuthorized) else { throw AnnexTransportError.trustRequired }
        guard response.status == 200 else { throw AnnexHTTPValidation.error(response) }
        if members != nil {
            let result = try JSONDecoder().decode(AnnexJSON.self, from: response.data)
            guard case .array? = result["added"], case .array(let skipped)? = result["skipped"],
                  !skipped.contains(where: { $0["reason"]?.string == "invalid" }) else {
                throw AnnexTransportError.malformedResponse
            }
            return nil
        }
        let snapshot = try JSONDecoder().decode(AnnexNetworkSnapshot.self, from: response.data)
        guard snapshot.version == 1, snapshot.joined else { throw AnnexTransportError.unsupportedCapability("network") }
        return snapshot
    }

    static let introductionTimeout: TimeInterval = 5
    /// First wait before trying a computer that did not answer again; doubles up to the maximum.
    static let introductionBackoffBase: TimeInterval = 30
    static let introductionBackoffMaximum: TimeInterval = 300

    /// Starts any pending introductions and returns without waiting for them (#1348): this is called while a
    /// computer's events and refresh wait, and the other computer may be asleep. When an introduction applied a
    /// view, the deferred-sync handler runs and the next `reapplyDeferredNetworkSync` returns `true`.
    public func introduceNetworkMembers() {
        guard networkStates.values.contains(where: \.needsIntroduction) else { return }
        introductionsRequested = true
        guard !introductionTaskRunning else { return }
        introductionTaskRunning = true
        Task {
            while introductionsRequested {
                introductionsRequested = false
                if await performNetworkIntroductions() {
                    introductionsAppliedViews = true
                    deferredNetworkRetryHandler?()
                }
            }
            introductionTaskRunning = false
        }
    }
    private func mayIntroduce(_ hostID: String) -> Bool {
        guard networkAuthorized(hostID) else { return false }
        return introductionBackoff[hostID].map { clock.monotonicNow() >= $0.retryAt } ?? true
    }
    private func delayIntroduction(_ hostID: String) {
        guard registrations[hostID] != nil else { return }
        let failures = (introductionBackoff[hostID]?.failures ?? 0) + 1
        let delay = min(Self.introductionBackoffBase * pow(2, Double(min(failures, 10) - 1)), Self.introductionBackoffMaximum)
        introductionBackoff[hostID] = (failures, clock.monotonicNow() + delay)
    }

    /// The phone vouches in both directions, preserving every record's pairing
    /// stamp and certPem. Failed/offline exchanges stay pending in the Keychain.
    /// Returns whether any network view was applied. A computer that fails is skipped until its wait ends
    /// or it reports a view itself.
    @discardableResult
    func performNetworkIntroductions() async -> Bool {
        guard !introducingNetwork else { return false }
        introducingNetwork = true
        defer { introducingNetwork = false }
        var applied = false
        for newcomer in networkStates.keys.sorted() where networkStates[newcomer]?.needsIntroduction == true {
            for existing in networkStates.keys.sorted() where existing != newcomer && mayIntroduce(newcomer) && mayIntroduce(existing) {
                let transports = (registrations[existing]?.transportID, registrations[newcomer]?.transportID)
                // The computer a failure counts against: the one being asked, else the newcomer.
                var asking = newcomer
                do {
                    // The newcomer first: waiting for it must not age the existing computer's view.
                    let new = try await networkRequest(hostID: newcomer, introduction: [existing, newcomer])
                    asking = existing
                    let old = try await networkRequest(hostID: existing, introduction: [existing, newcomer])
                    asking = newcomer
                    guard let old, let new, let desktop = new.members.first(where: { $0.isSelf == true }) else { continue }
                    applied = true
                    try await reconcileNetwork(old, from: existing)
                    try await reconcileNetwork(new, from: newcomer)
                    guard networkStates[newcomer] != nil, networkStates[existing] != nil else { break }
                    let ended = AnnexRemovalIndex(AnnexNetworkRemoval.unique(networkStates.values.flatMap(\.removals)))
                    let active = old.members.filter { !ended.ends($0.fingerprint.lowercased(), pairingID: $0.pairingId, joinedAt: $0.joinedAt) }
                    _ = try await networkRequest(hostID: newcomer, members: active, introduction: [existing, newcomer])
                    asking = existing
                    _ = try await networkRequest(hostID: existing, members: [desktop], introduction: [existing, newcomer])
                    asking = newcomer
                    guard networkStates[newcomer] != nil, networkStates[existing] != nil else { break }
                    networkStates[newcomer]?.needsIntroduction = false
                    try await saveNetworkState(for: newcomer)
                    break
                } catch {
                    // Stays pending; a later refresh or reconnect retries. A local change to either computer
                    // (moving, re-pairing or removing it) interrupts the exchange without either having failed.
                    if transports == (registrations[existing]?.transportID, registrations[newcomer]?.transportID),
                       networkAuthorized(existing), networkAuthorized(newcomer) {
                        delayIntroduction(asking)
                    }
                }
            }
        }
        return applied
    }
}
