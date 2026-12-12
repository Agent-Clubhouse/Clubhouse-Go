import Foundation

/// Evidence belongs to one HTTP request or socket, never to the reusable session.
/// A rejection is sticky: later callbacks cannot turn it into a retryable failure.
nonisolated final class AnnexConnectionFailure: @unchecked Sendable {
    enum PinOutcome: Sendable, Equatable {
        case notEvaluated, accepted, rejected, mismatch
    }
    private let lock = NSLock()
    private var outcome: PinOutcome = .notEvaluated

    @discardableResult
    func record(_ value: PinOutcome) -> PinOutcome {
        lock.withLock {
            switch outcome {
            case .mismatch: break
            case .rejected: if case .mismatch = value { outcome = value }
            case .notEvaluated, .accepted: outcome = value
            }
            return outcome
        }
    }

    /// Preserve the delegate's decision even when URLSession wraps its cancellation
    /// in a network error. A generic TLS/cancellation code alone proves nothing.
    func classify(_ error: Error) -> Error {
        let outcome = lock.withLock { self.outcome }
        switch outcome {
        case .mismatch: return AnnexTransportError.identityMismatch
        case .rejected: return AnnexTransportError.trustRequired
        case .notEvaluated, .accepted: break
        }
        guard case .accepted = outcome, let url = error as? URLError,
              url.code == .secureConnectionFailed || url.code == .cancelled else { return error }
        guard let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? URLError,
              Self.isNetworkFailure(underlying.code) else { return error }
        return underlying
    }

    private static func isNetworkFailure(_ code: URLError.Code) -> Bool {
        switch code {
        case .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
             .networkConnectionLost, .notConnectedToInternet, .internationalRoamingOff,
             .callIsActive, .dataNotAllowed: true
        default: false
        }
    }
}
