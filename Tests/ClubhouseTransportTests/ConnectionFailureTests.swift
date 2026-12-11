import Foundation
import Testing
@testable import ClubhouseTransport

private let networkFailures: [URLError.Code] = [
    .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
    .networkConnectionLost, .notConnectedToInternet, .internationalRoamingOff,
    .callIsActive, .dataNotAllowed
]
private let trustFailures: [URLError.Code] = [
    .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
    .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired,
    .userCancelledAuthentication
]
private let syntheticLeaf = Data("synthetic pinned certificate bytes; never sent over a connection".utf8)

private func failureDelegate() throws -> AnnexPinnedSessionDelegate {
    let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "synthetic.invalid", port: 4321),
                                   verifiedHostID: "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
                                   verifiedCertificatePin: AnnexCertificatePin(sha256: AnnexCertificatePin.digest(syntheticLeaf)))
    return AnnexPinnedSessionDelegate(host: host, clientIdentity: nil)
}

private func wrapped(_ code: URLError.Code, cause: URLError.Code? = nil) -> URLError {
    URLError(code, userInfo: cause.map { [NSUnderlyingErrorKey: URLError($0)] } ?? [:])
}

/// First attempt exercises the production classifier; a second attempt stops the
/// loop. No URLSession, sockets, certificates, or network traffic are created.
private actor FailureIO: AnnexIO {
    let error: Error
    private(set) var attempts = 0
    init(_ error: Error) { self.error = error }
    func perform(_ request: URLRequest) throws -> AnnexHTTPResponse {
        attempts += 1
        if attempts == 1 { throw error }
        throw AnnexTransportError.trustRequired
    }
    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket {
        Issue.record("A failed identity read must never open a socket")
        throw AnnexTransportError.trustRequired
    }
}

private func expectConnectionPath(_ error: Error, retries: Bool, terminal: AnnexTransportError = .trustRequired) async throws {
    let host = try failureDelegate().host
    let credentials = MemoryAnnexCredentialStore()
    await credentials.save(try AnnexCredential(bearerToken: "synthetic-only"), for: host.hostID)
    let io = FailureIO(error)
    let transport = AnnexTransport(host: host, credentials: credentials, io: io,
                                   backoff: AnnexBackoff(initialSeconds: 0.05, maximumSeconds: 0.05))
    let events = await transport.events()
    try await transport.connect()
    var reconnects = 0
    for try await event in events {
        if case .connection(.reconnecting(let attempt, let delay)) = event {
            reconnects += 1
            #expect(attempt == 1)
            #expect((0.025...0.05).contains(delay))
        }
        if case .connection(.failed(let failure)) = event {
            #expect(failure == terminal)
            break
        }
    }
    #expect(reconnects == (retries ? 1 : 0))
    #expect(await io.attempts == (retries ? 2 : 1))
    await transport.disconnect()
}

@Suite(.timeLimit(.minutes(1))) struct ConnectionFailureTests {
    @Test(arguments: networkFailures)
    func explicitNetworkFailuresUseNormalBackoff(code: URLError.Code) async throws {
        let delegate = try failureDelegate()
        try await expectConnectionPath(delegate.connectionFailure.classify(URLError(code)), retries: true)
    }

    @Test(arguments: [URLError.Code.secureConnectionFailed, .cancelled], networkFailures)
    func acceptedPinAndNetworkCauseUseNormalBackoff(code: URLError.Code, cause: URLError.Code) async throws {
        let delegate = try failureDelegate()
        #expect(delegate.acceptsServerCertificate(syntheticLeaf))
        let error = delegate.connectionFailure.classify(wrapped(code, cause: cause))
        #expect((error as? URLError)?.code == cause)
        try await expectConnectionPath(error, retries: true)
    }

    @Test(arguments: [URLError.Code.secureConnectionFailed, .cancelled])
    func missingPinOutcomeStaysTerminalEvenWithNetworkCause(code: URLError.Code) async throws {
        let delegate = try failureDelegate()
        try await expectConnectionPath(delegate.connectionFailure.classify(wrapped(code, cause: .networkConnectionLost)), retries: false)
    }

    @Test(arguments: [URLError.Code.secureConnectionFailed, .cancelled])
    func acceptedPinWithoutProvenNetworkCauseStaysTerminal(code: URLError.Code) async throws {
        let delegate = try failureDelegate()
        #expect(delegate.acceptsServerCertificate(syntheticLeaf))
        for cause in [nil, URLError.Code.unknown, .serverCertificateUntrusted] {
            try await expectConnectionPath(delegate.connectionFailure.classify(wrapped(code, cause: cause)), retries: false)
        }
    }

    @Test(arguments: networkFailures + trustFailures + [.secureConnectionFailed, .cancelled])
    func recordedPinMismatchNeverRetries(code: URLError.Code) async throws {
        let delegate = try failureDelegate()
        #expect(!delegate.acceptsServerCertificate(Data("different synthetic certificate bytes".utf8)))
        // A later matching callback must not erase the mismatch.
        #expect(!delegate.acceptsServerCertificate(syntheticLeaf))
        let error = delegate.connectionFailure.classify(wrapped(code, cause: .networkConnectionLost))
        #expect(error as? AnnexTransportError == .identityMismatch)
        try await expectConnectionPath(error, retries: false, terminal: .identityMismatch)
    }

    @Test(arguments: trustFailures)
    func explicitTrustErrorsStayTerminalAfterAcceptedPin(code: URLError.Code) async throws {
        let delegate = try failureDelegate()
        #expect(delegate.acceptsServerCertificate(syntheticLeaf))
        try await expectConnectionPath(delegate.connectionFailure.classify(wrapped(code, cause: .networkConnectionLost)), retries: false)
    }

    @Test func pinAcceptanceCannotCarryIntoAnotherRequestOrSocket() async throws {
        let earlier = try failureDelegate()
        #expect(earlier.acceptsServerCertificate(syntheticLeaf))
        let error = wrapped(.secureConnectionFailed, cause: .networkConnectionLost)
        try await expectConnectionPath(earlier.connectionFailure.classify(error), retries: true)
        let later = try failureDelegate()
        try await expectConnectionPath(later.connectionFailure.classify(error), retries: false)
    }

    @Test func rejectedChallengeOverridesNetworkFailureAndLaterAcceptance() async throws {
        let delegate = try failureDelegate()
        delegate.connectionFailure.record(.rejected)
        #expect(!delegate.acceptsServerCertificate(syntheticLeaf))
        try await expectConnectionPath(delegate.connectionFailure.classify(URLError(.networkConnectionLost)), retries: false)
    }

    @Test func unknownUnderlyingTrustFailureStaysTerminal() async throws {
        let delegate = try failureDelegate()
        #expect(delegate.acceptsServerCertificate(syntheticLeaf))
        let unknown = NSError(domain: NSOSStatusErrorDomain, code: -1,
                              userInfo: [NSUnderlyingErrorKey: URLError(.networkConnectionLost)])
        let error = URLError(.secureConnectionFailed, userInfo: [NSUnderlyingErrorKey: unknown])
        try await expectConnectionPath(delegate.connectionFailure.classify(error), retries: false)
    }
}
