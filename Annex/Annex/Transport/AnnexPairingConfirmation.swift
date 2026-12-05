import Foundation

/// A revocable, in-memory user decision for one immutable invitation target.
public final class AnnexPairingConfirmation: @unchecked Sendable {
    public let id = UUID()
    private let lock = NSLock()
    private let hostID: String
    private let pin: AnnexCertificatePin
    private let routes: [AnnexEndpoint]
    private var revoked = false
    private var completed = false
    // ARC-only: value fields and a lock; no actor-bound teardown.
    deinit {}
    public init(hostID: String, certificatePin: AnnexCertificatePin, routes: [AnnexEndpoint]) {
        self.hostID = hostID; self.pin = certificatePin; self.routes = routes
    }
    /// Completion is the final user decision; subsequent presentation changes cannot undo it.
    @discardableResult public func cancel() -> Bool {
        lock.withLock {
            guard !completed else { return false }
            revoked = true
            return true
        }
    }
    public func check(_ host: TrustedAnnexHost, introduction: Bool = false) throws {
        try lock.withLock {
            guard !revoked, host.hostID == hostID, host.certificatePin == pin,
                  (introduction || routes.contains(where: { $0.sameAddress(as: host.endpoint) })), !introduction || completed else {
                throw AnnexTransportError.trustRequired
            }
        }
    }
    public func complete(_ host: TrustedAnnexHost) throws {
        try lock.withLock {
            guard !revoked, host.hostID == hostID, host.certificatePin == pin,
                  routes.contains(where: { $0.sameAddress(as: host.endpoint) }) else { throw AnnexTransportError.trustRequired }
            completed = true
        }
    }
}
