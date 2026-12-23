import Foundation

/// Introduces a newly paired computer to the ones already in the network: when to try, and the requests
/// it sends. `AnnexTransportRegistry` owns it and runs the exchange (below).
nonisolated struct AnnexNetworkIntroducer: Sendable {
    static let timeout: TimeInterval = 5
    /// First wait before trying a computer that did not answer again; doubles up to the maximum.
    static let backoffBase: TimeInterval = 30
    static let backoffMaximum: TimeInterval = 300

    private struct Backoff: Sendable { let failures: Int, retryAt: TimeInterval }
    /// Computers that did not complete an introduction, and when to try them again (monotonic seconds).
    private var backoff: [String: Backoff] = [:]
    /// Introductions run in one background task (#1348); a request made while it runs is served by another pass.
    private var requested = false
    private var taskRunning = false
    private var exchanging = false
    /// Set when an introduction applied a network view outside its caller, until a re-apply reports it.
    private var appliedViews = false

    /// Returns whether the caller starts the background task.
    mutating func request() -> Bool {
        requested = true
        guard !taskRunning else { return false }
        taskRunning = true
        return true
    }
    /// Returns whether the task has another pass to run; when not, the task is over.
    mutating func beginPass() -> Bool {
        guard requested else {
            taskRunning = false
            return false
        }
        requested = false
        return true
    }
    mutating func beginExchange() -> Bool {
        guard !exchanging else { return false }
        exchanging = true
        return true
    }
    mutating func endExchange() { exchanging = false }
    mutating func noteAppliedViews() { appliedViews = true }
    mutating func takeAppliedViews() -> Bool {
        defer { appliedViews = false }
        return appliedViews
    }

    func isWaiting(_ hostID: String, now: TimeInterval) -> Bool { backoff[hostID].map { now < $0.retryAt } ?? false }
    mutating func delay(_ hostID: String, now: TimeInterval) {
        let failures = (backoff[hostID]?.failures ?? 0) + 1
        let delay = min(Self.backoffBase * pow(2, Double(min(failures, 10) - 1)), Self.backoffMaximum)
        backoff[hostID] = Backoff(failures: failures, retryAt: now + delay)
    }
    /// It answered, was paired again or was removed: nothing to wait for.
    mutating func clearDelay(_ hostID: String) { backoff.removeValue(forKey: hostID) }

    /// Reads a computer's view, or posts `members` to it.
    static func urlRequest(to endpoint: AnnexEndpoint, posting members: [AnnexNetworkMember]?) throws -> URLRequest {
        var path = ["api", "v1", "mobile", "network"]
        if members != nil { path.append("members") }
        var request = URLRequest(url: try endpoint.url(path: path))
        request.timeoutInterval = timeout
        request.setValue(AnnexClientInfo.currentHeader(), forHTTPHeaderField: AnnexClientInfo.headerName)
        if let members {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            struct Body: Encodable { let members: [AnnexNetworkMember] }
            let body = try JSONEncoder().encode(Body(members: members))
            request.httpBody = body
            guard body.count <= 512 * 1024 else { throw AnnexTransportError.commandTooLarge }
        }
        return request
    }
    static func view(from response: AnnexHTTPResponse) throws -> AnnexNetworkSnapshot {
        guard response.status == 200 else { throw AnnexHTTPValidation.error(response) }
        let snapshot = try JSONDecoder().decode(AnnexNetworkSnapshot.self, from: response.data)
        guard snapshot.version == 1, snapshot.joined else { throw AnnexTransportError.unsupportedCapability("network") }
        return snapshot
    }
    static func checkPosted(_ response: AnnexHTTPResponse) throws {
        guard response.status == 200 else { throw AnnexHTTPValidation.error(response) }
        let result = try JSONDecoder().decode(AnnexJSON.self, from: response.data)
        guard case .array? = result["added"], case .array(let skipped)? = result["skipped"],
              !skipped.contains(where: { $0["reason"]?.string == "invalid" }) else {
            throw AnnexTransportError.malformedResponse
        }
    }
}

// The exchange, on the registry's executor.
extension AnnexTransportRegistry {
    static var introductionTimeout: TimeInterval { AnnexNetworkIntroducer.timeout }
    static var introductionBackoffBase: TimeInterval { AnnexNetworkIntroducer.backoffBase }

    /// Starts any pending introductions and returns without waiting for them (#1348): this is called while a
    /// computer's events and refresh wait, and the other computer may be asleep. When an introduction applied a
    /// view, the deferred-sync handler runs and the next `reapplyDeferredNetworkSync` returns `true`.
    public func introduceNetworkMembers() {
        guard networkStates.values.contains(where: \.needsIntroduction), introducer.request() else { return }
        Task {
            while introducer.beginPass() {
                if await performNetworkIntroductions() {
                    introducer.noteAppliedViews()
                    deferred.retryHandler?()
                }
            }
        }
    }
    private func mayIntroduce(_ hostID: String) -> Bool {
        networkAuthorized(hostID) && !introducer.isWaiting(hostID, now: clock.monotonicNow())
    }
    /// The phone vouches in both directions, preserving every record's pairing
    /// stamp and certPem. Failed/offline exchanges stay pending in the saved record.
    /// Returns whether any network view was applied. A computer that fails is skipped until its wait ends
    /// or it reports a view itself.
    @discardableResult
    func performNetworkIntroductions() async -> Bool {
        guard introducer.beginExchange() else { return false }
        defer { introducer.endExchange() }
        var applied = false
        for newcomer in networkStates.keys.sorted() where networkStates[newcomer]?.needsIntroduction == true {
            for existing in networkStates.keys.sorted() where existing != newcomer && mayIntroduce(newcomer) && mayIntroduce(existing) {
                let transports = (registrations[existing]?.transportID, registrations[newcomer]?.transportID)
                let parties = [existing, newcomer]
                // The computer a failure counts against: the one being asked, else the newcomer.
                var asking = newcomer
                do {
                    // The newcomer first: waiting for it must not age the existing computer's view.
                    let new = try AnnexNetworkIntroducer.view(from: await introductionResponse(from: newcomer, parties: parties))
                    asking = existing
                    let old = try AnnexNetworkIntroducer.view(from: await introductionResponse(from: existing, parties: parties))
                    asking = newcomer
                    guard let desktop = new.members.first(where: { $0.isSelf == true }) else { continue }
                    applied = true
                    // A view kept for later (the phone locked, or another change came first) may hold a removal that
                    // isn't applied yet, so nothing is posted. The introduction stays pending.
                    guard try await reconcileNetwork(old, from: existing), try await reconcileNetwork(new, from: newcomer),
                          deferred[existing] == nil, deferred[newcomer] == nil else { break }
                    guard networkStates[newcomer] != nil, networkStates[existing] != nil else { break }
                    let ended = AnnexRemovalIndex(AnnexNetworkRemoval.unique(networkStates.values.flatMap(\.removals)))
                    let active = old.members.filter { !ended.ends($0.fingerprint.lowercased(), pairingID: $0.pairingId, joinedAt: $0.joinedAt) }
                    try AnnexNetworkIntroducer.checkPosted(await introductionResponse(from: newcomer, posting: active, parties: parties))
                    asking = existing
                    try AnnexNetworkIntroducer.checkPosted(await introductionResponse(from: existing, posting: [desktop], parties: parties))
                    asking = newcomer
                    guard networkStates[newcomer] != nil, networkStates[existing] != nil else { break }
                    // Not rolled back when the save fails: the exchange itself is complete.
                    networkStates[newcomer]?.needsIntroduction = false
                    try await saveNetworkState(for: newcomer)
                    break
                } catch {
                    // Stays pending; a later refresh or reconnect retries. A local change to either computer
                    // (moving, re-pairing or removing it) interrupts the exchange without either having failed.
                    if transports == (registrations[existing]?.transportID, registrations[newcomer]?.transportID),
                       networkAuthorized(existing), networkAuthorized(newcomer) {
                        introducer.delay(asking, now: clock.monotonicNow())
                    }
                }
            }
        }
        return applied
    }
    /// Authentication on these routes is the pinned client certificate. No source desktop's bearer token
    /// is ever sent to another desktop. Every party must be authorized before and after the request.
    private func introductionResponse(from hostID: String, posting members: [AnnexNetworkMember]? = nil, parties: [String]) async throws -> AnnexHTTPResponse {
        guard let registration = registrations[hostID], let identity = identities[hostID], networkStates[hostID] != nil else {
            throw AnnexTransportError.credentialMissing
        }
        let request = try AnnexNetworkIntroducer.urlRequest(to: registration.host.endpoint, posting: members)
        guard parties.allSatisfy(networkAuthorized) else { throw AnnexTransportError.trustRequired }
        let response = try await pairingIO(registration.host, identity).perform(request)
        guard registrations[hostID]?.transportID == registration.transportID, parties.allSatisfy(networkAuthorized) else { throw AnnexTransportError.trustRequired }
        return response
    }
}
