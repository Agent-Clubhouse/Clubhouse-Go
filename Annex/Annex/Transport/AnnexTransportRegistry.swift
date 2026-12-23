import Foundation
import Security

/// Composition root for presentation. UI never reads bearer tokens or private
/// keys. Legacy trust-all credentials are deliberately not migrated implicitly.
public actor AnnexTransportRegistry {
    public enum Persistence: Sendable { case sessionOnly, persistent }
    private let pairings: (any AnnexPairingStore)?
    // State without `private` is shared with the registry's extensions in AnnexNetworkSync and AnnexNetworkIntroducer.
    private var busyHosts: Set<String> = [] {
        // A deferred sync kept because its host was busy is retried once the hold clears.
        didSet { if !deferred.isEmpty { deferred.holdsCleared(oldValue.subtracting(busyHosts)) } }
    }
    var revision = UUID()
    private let credentials: any AnnexCredentialStore
    private let sessionCredentials = MemoryAnnexCredentialStore()
    let pairingIO: @Sendable (TrustedAnnexHost, AnnexClientIdentity) -> any AnnexIO
    var registrations: [String: Registration] = [:]
    var invitationConfirmations: [String: AnnexPairingConfirmation] = [:]
    /// A confirmed invitation pairing held in memory until its decision is approved.
    struct PendingPairing: Sendable {
        let confirmation: AnnexPairingConfirmation?
        var registration: Registration
        var record: AnnexSavedPairing?
        let credential: AnnexCredential
        let persistence: Persistence
        let identity: AnnexClientIdentity
        var network: AnnexNetworkState?
        let routes: [AnnexEndpoint]
    }
    var pendingPairings: [String: PendingPairing] = [:]
    struct LockedPairingStoreError: Error {}
    var networkStates: [String: AnnexNetworkState] = [:]
    var networkRefusals: Set<String> = []
    var deferred = AnnexDeferredNetworkSync()
    var isPhoneLocked: @Sendable () async -> Bool = { false }
    var introducer = AnnexNetworkIntroducer()
    let clock: AnnexClock
    /// Hosts whose saved record a route update is reading and writing back; other changes to that record wait.
    private var routeUpdates: Set<String> = []
    /// Network-state saves in progress per host. Nothing waits for them: forgetting, re-pairing and moving
    /// interrupt them, and a route update is put off until they end.
    private var networkSaves: [String: Int] = [:]
    /// The latest routes reported during a network-state save, for the pairing they were reported by.
    private var deferredRoutes: [String: (incarnation: UUID, reported: [AnnexEndpoint])] = [:]
    private var recordWaiters: [CheckedContinuation<Void, Never>] = []
    private var savedNetworks = AnnexSavedNetworkCache()
    var identities: [String: AnnexClientIdentity] = [:]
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
                guard AnnexNetworkReconciler.canJoin(host.hostID, approved: approvedStates) else { throw AnnexTransportError.commandTooLarge }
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
            let network = result.pairing.map {
                AnnexNetworkReconciler.joining(host.hostID, pin: host.certificatePin, pairing: $0, serverPairing: result.serverPairing,
                                               approved: approvedStates, phones: phoneFingerprints(), needsIntroduction: keptPairing != nil)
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
        introducer.clearDelay(host.hostID)
        deferred.hostRepaired(host.hostID, replacing: registrations[host.hostID]?.pairingIncarnation)
        identities[host.hostID] = pending.identity
        invitationConfirmations[host.hostID] = pending.confirmation
        registrations[host.hostID] = registration
        setAlternates(pending.routes, hostID: host.hostID)
        // This desktop's pairing is saved and current. Sharing its network state with
        // the other desktops is best effort: a failed save keeps that desktop's
        // previous state in memory too, matching its saved record.
        if let network = pending.network {
            for id in Array(networkStates.keys) where id != host.hostID && networkAuthorized(id) {
                _ = try? await commitNetworkState(for: id) { $0.pairing = network.pairing; $0.observations = network.observations }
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
            let merged = AnnexNetworkReconciler.Restoration(saved.map { ($0.host.hostID, $0.host.certificatePin, $0.network) },
                                                            phones: Self.phoneFingerprints(saved.map { ($0.host.hostID, $0.identity) }))
            // A previous process may have stopped after copying the journal to
            // only some items. Spread it before deleting any ended pairing.
            for change in (merged.needsStampsFirst ? [merged.stamping] : []) + [merged.updating] {
                for index in saved.indices {
                    guard let previous = saved[index].network else { continue }
                    guard requestedRevision == revision else { return all() }
                    let updated = change(previous, saved[index].host.hostID, saved[index].host.certificatePin)
                    saved[index].network = updated
                    if updated != previous { try await storeRecord(saved[index]) }
                }
            }
            for pairing in saved where registrations[pairing.host.hostID] == nil {
                guard requestedRevision == revision else { break }
                guard !busyHosts.contains(pairing.host.hostID) else { continue }
                if let network = pairing.network, merged.ends(pairing.host.hostID, state: network, phone: try pairing.identity.fingerprint) {
                    try await eraseRecord(hostID: pairing.host.hostID)
                    continue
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
    func removeRegistration(hostID: String, reserved: Bool = false, deferWhenLocked: Bool = false) async throws {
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
            try await commitNetworkState(for: id, deferWhenLocked: deferWhenLocked) { $0.observations?.removeValue(forKey: hostID) }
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
        deferred.hostRemoved(hostID, hosts: deferredHosts())
        identities.removeValue(forKey: hostID)
        alternates.removeValue(forKey: hostID)
        deferredRoutes.removeValue(forKey: hostID)
        introducer.clearDelay(hostID)
    }

    // MARK: Saved records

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
        let before = savedNetworks.writes
        let records = try await pairings.loadAll()
        for record in records { savedNetworks.noteLoaded(record, since: before[record.host.hostID]) }
        return records
    }
    private func loadRecord(hostID: String) async throws -> AnnexSavedPairing? {
        guard let pairings else { return nil }
        let before = savedNetworks.writes[hostID]
        let record = try await pairings.load(hostID: hostID)
        if let record { savedNetworks.noteLoaded(record, since: before) }
        return record
    }
    private func storeRecord(_ record: AnnexSavedPairing) async throws {
        guard let pairings else { return }
        savedNetworks.beginWrite(record.host.hostID)
        do { try await pairings.save(record) } catch { savedNetworks.endWrite(record.host.hostID); throw error }
        savedNetworks.endWrite(record.host.hostID, saved: record)
    }
    private func eraseRecord(hostID: String) async throws {
        guard let pairings else { return }
        savedNetworks.beginWrite(hostID)
        defer { savedNetworks.endWrite(hostID) }
        try await pairings.remove(hostID: hostID)
    }

    // MARK: Network membership

    /// Changes a host's network state and saves it. A failed save puts the previous state back, unless
    /// something else changed it meanwhile, and throws. Returns whether the registry is still at
    /// `expected`: a caller that suspended across another operation must stop.
    @discardableResult
    func commitNetworkState(for hostID: String, at expected: UUID? = nil, deferWhenLocked: Bool = false,
                            _ change: (inout AnnexNetworkState) -> Void) async throws -> Bool {
        if let previous = networkStates[hostID] {
            var updated = previous
            change(&updated)
            networkStates[hostID] = updated
            do { try await saveNetworkState(for: hostID, deferWhenLocked: deferWhenLocked) }
            catch {
                if networkStates[hostID] == updated { networkStates[hostID] = previous }
                throw error
            }
        }
        return expected == nil || expected == revision
    }
    /// Saves only for a desktop no other operation holds, checked before and after loading,
    /// so a concurrent removal or replacement can't have its record written back.
    func saveNetworkState(for hostID: String, deferWhenLocked: Bool = false) async throws {
        await waitForRouteUpdate(hostID: hostID)
        // Already saved: nothing to load, decode or write.
        if let state = networkStates[hostID], savedNetworks.holds(state, hostID: hostID) { return }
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
    /// Applies one view: `AnnexNetworkReconciler` decides, this saves and activates. Returns false when
    /// another operation interrupted it.
    func applyNetwork(_ view: AnnexNetworkSnapshot, from source: String, deferWhenLocked: Bool) async throws -> Bool {
        guard networkAuthorized(source), let own = networkStates[source], let identity = identities[source] else { return false }
        let started = revision
        let approved = Set(networkStates.keys.filter(networkAuthorized))
        let reconciler = AnnexNetworkReconciler(source: source, own: own, phone: try identity.fingerprint, states: networkStates, approved: approved,
                                                pins: registrations.mapValues(\.host.certificatePin))
        if reconciler.leavesNetwork(view) {
            try await forgetNetwork(deferWhenLocked: deferWhenLocked)
            return true
        }
        if AnnexDeferredNetworkSync.isAnswer(view) { networkRefusals.remove(source) }
        let merge = try reconciler.merge(view)
        if merge.needsStampsFirst {
            for id in approved.sorted() where networkStates[id] != nil && networkAuthorized(id) {
                guard try await commitNetworkState(for: id, at: started, deferWhenLocked: deferWhenLocked, { merge.stamping(&$0, hostID: id) }) else { return false }
            }
        }
        let plan = merge.plan(states: networkStates, phones: phoneFingerprints())
        for id in approved.sorted() where networkStates[id] != nil && networkAuthorized(id) {
            guard try await commitNetworkState(for: id, at: started, deferWhenLocked: deferWhenLocked, { plan.updating(&$0, hostID: id) }) else { return false }
        }
        for id in Array(networkStates.keys) where networkAuthorized(id) {
            guard let state = networkStates[id], plan.removes(id, state: state) else { continue }
            try await removeRegistration(hostID: id, deferWhenLocked: deferWhenLocked)
            guard started == revision else { return false }
        }
        for id in plan.members.keys.sorted() {
            guard started == revision else { return false }
            guard let member = plan.members[id] else { continue }
            if registrations[id] != nil {
                try await learnRoutes(hostID: id, member.endpoints, deferWhenLocked: deferWhenLocked)
                continue
            }
            // Another operation owns this desktop (pairing, restoring or waiting for confirmation).
            guard !busyHosts.contains(id), pendingPairings[id] == nil else { continue }
            // A view can finish removing its sender and updating known members,
            // but that removed sender no longer vouches for new desktop trust.
            guard networkStates[source] != nil, let addition = plan.addition(id) else { continue }
            guard try await add(addition, hostID: id, identity: identity, at: started, deferWhenLocked: deferWhenLocked) else { return false }
        }
        return started == revision
    }
    private func add(_ addition: AnnexNetworkReconciler.Plan.Addition, hostID id: String, identity: AnnexClientIdentity,
                     at started: UUID, deferWhenLocked: Bool) async throws -> Bool {
        let host = addition.host, member = addition.member
        let credential = try AnnexCredential(bearerToken: "mtls-network-member")
        try await savePairing(AnnexSavedPairing(host: host, alias: member.name, routes: member.endpoints, identity: identity, credential: credential, network: addition.state),
                              deferWhenLocked: deferWhenLocked)
        guard started == revision else {
            try await removePairing(hostID: id, deferWhenLocked: deferWhenLocked)
            return false
        }
        try await credentials.save(credential, for: id)
        guard started == revision else {
            try await removePairing(hostID: id, deferWhenLocked: deferWhenLocked)
            try await credentials.remove(for: id)
            return false
        }
        let transport = AnnexTransport(host: host, credentials: credentials, clientIdentity: identity, io: pairingIO(host, identity))
        registrations[id] = Registration(clientIdentity: identity, host: host, alias: member.name, transport: transport)
        identities[id] = identity
        networkStates[id] = addition.state
        setAlternates(member.endpoints, hostID: id)
        return true
    }
    /// Approved, and held by no other operation.
    func networkAuthorized(_ hostID: String) -> Bool {
        guard !busyHosts.contains(hostID), let registration = registrations[hostID] else { return false }
        guard let decisionID = registration.invitationID else { return true }
        guard registration.invitationApproved, let confirmation = invitationConfirmations[hostID], confirmation.id == decisionID else { return false }
        return (try? confirmation.check(registration.host, introduction: true)) != nil
    }
    /// This phone's fingerprint as each host knows it.
    func phoneFingerprints() -> [String: String] { Self.phoneFingerprints(identities.map { ($0.key, $0.value) }) }
    private static func phoneFingerprints(_ identities: [(String, AnnexClientIdentity)]) -> [String: String] {
        Dictionary(identities.compactMap { id, identity in (try? identity.fingerprint).map { (id, $0) } }, uniquingKeysWith: { first, _ in first })
    }
}
