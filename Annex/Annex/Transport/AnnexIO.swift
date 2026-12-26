import Foundation
import Security

/// A task lease outlives the socket wrapper when cancel is still completing.
/// Releasing the caller's IO must not invalidate its session before the close frame is sent.
nonisolated final class AnnexWebSocketOwnerLease: @unchecked Sendable {
    private let lock = NSLock()
    private var owner: PinnedAnnexIO?
    init(_ owner: PinnedAnnexIO) { self.owner = owner }
    func complete() {
        // Run the owner's deinit outside our lock (it invalidates the URLSession).
        let released = lock.withLock { let value = owner; owner = nil; return value }
        withExtendedLifetime(released) {}
    }
}

nonisolated extension AnnexEndpoint {
    /// Whether a host and port match exactly this endpoint.
    func matches(host rawHost: String?, port rawPort: Int?) -> Bool {
        rawHost?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")) == host && rawPort == Int(port)
    }
    /// Whether an authentication challenge comes from exactly this host and port.
    func matches(_ space: URLProtectionSpace) -> Bool { matches(host: space.host, port: space.port) }
}

/// Pinned leaf certificate plus exact endpoint; TLS interception, DNS changes
/// and a forged certificate common name cannot replace the approved host.
nonisolated final class AnnexPinnedSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    let host: TrustedAnnexHost
    let connectionFailure = AnnexConnectionFailure()
    let clientIdentity: AnnexClientIdentity?
    let diagnostic: AnnexDiagnosticSpan?
    private let operationDiagnostic: AnnexDiagnosticSpan?
    let telemetry: AnnexTelemetry
    private let socketOwner: AnnexWebSocketOwnerLease?
    init(host: TrustedAnnexHost, clientIdentity: AnnexClientIdentity?, diagnostic: AnnexDiagnosticSpan? = nil, telemetry: AnnexTelemetry = .shared, socketOwner: AnnexWebSocketOwnerLease? = nil, operationDiagnostic: AnnexDiagnosticSpan? = nil) {
        self.host = host; self.clientIdentity = clientIdentity; self.diagnostic = diagnostic; self.telemetry = telemetry
        self.socketOwner = socketOwner
        self.operationDiagnostic = operationDiagnostic
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        // Completion metrics can arrive after the HTTP span ended. A dedicated child
        // preserves them; the generation fence rejects callbacks from cleared captures.
        guard let diagnostic else { return }
        let timing = telemetry.begin(.httpTiming, parent: diagnostic)
        defer { timing.end() }
        if let error = task.error { timing.fail(error) }
        // A zero means no completion observed, including stages skipped on a reused
        // connection. Never inspect metrics.request/response or remote addresses.
        let transactions = Array(metrics.transactionMetrics.prefix(4))
        let stages: [(AnnexDiagnosticNumber, Bool)] = [
            (.dnsCompleted, transactions.contains { $0.domainLookupEndDate != nil }),
            (.connectCompleted, transactions.contains { $0.connectEndDate != nil }),
            (.tlsCompleted, transactions.contains { $0.secureConnectionEndDate != nil }),
            (.requestSent, transactions.contains { $0.requestEndDate != nil }),
            (.responseStarted, transactions.contains { $0.responseStartDate != nil }),
            (.connectionReused, transactions.contains { $0.isReusedConnection })
        ]
        for span in [timing, diagnostic, operationDiagnostic].compactMap({ $0 }) {
            for (stage, completed) in stages { span.number(stage, completed ? 1 : 0) }
        }
        // Only durations, never metrics.request/response, network addresses, protocols or headers.
        for transaction in transactions {
            func duration(_ key: AnnexDiagnosticNumber, _ start: Date?, _ end: Date?) {
                if let start, let end { timing.number(key, end.timeIntervalSince(start) * 1000) }
            }
            duration(.dnsMs, transaction.domainLookupStartDate, transaction.domainLookupEndDate)
            duration(.connectMs, transaction.connectStartDate, transaction.connectEndDate)
            duration(.tlsMs, transaction.secureConnectionStartDate, transaction.secureConnectionEndDate)
            duration(.firstByteMs, transaction.requestStartDate, transaction.responseStartDate)
        }
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        authenticate(challenge)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        authenticate(challenge)
    }
    private func authenticate(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let trace = telemetry.begin(.tls, parent: diagnostic)
        defer { trace.end() }
        func reject(_ failure: AnnexDiagnosticFailure, recordFailure: Bool = true) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            if recordFailure { connectionFailure.record(.rejected) }
            trace.fail(failure)
            return (.cancelAuthenticationChallenge, nil)
        }
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodClientCertificate {
            guard host.endpoint.matches(challenge.protectionSpace), let clientIdentity else { return reject(.authentication) }
            trace.event(.authenticated)
            return (.useCredential, URLCredential(identity: clientIdentity.securityIdentity, certificates: nil, persistence: .none))
        }
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              host.endpoint.matches(challenge.protectionSpace),
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else { return reject(.trust) }
        guard acceptsServerCertificate(SecCertificateCopyData(leaf) as Data) else { return reject(.trust, recordFailure: false) }
        trace.event(.authenticated)
        return (.useCredential, URLCredential(trust: trust))
    }
    /// Called only after extracting server trust for this delegate's exact endpoint.
    func acceptsServerCertificate(_ certificateDER: Data) -> Bool {
        let matches = host.certificatePin.matches(certificateDER: certificateDER)
        return connectionFailure.record(matches ? .accepted : .mismatch) == .accepted
    }
    /// Even same-host redirects can transform a POST into a GET. All redirect
    /// responses are surfaced to the caller; credentials never follow redirects.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        socketOwner?.complete()
        #if DEBUG
        // Publish the completion diagnostic after retiring the lease, so observers
        // can check owner release without racing the remainder of this callback.
        if let socket = task as? URLSessionWebSocketTask {
            let trace = telemetry.begin(.websocket, parent: diagnostic)
            trace.event(.socketTaskCompleted)
            trace.number(.webSocketCloseCode, Double(socket.closeCode.rawValue))
            trace.number(.webSocketTaskState, Double(socket.state.rawValue))
            if let error { trace.fail(error) }
            trace.end()
        }
        #endif
    }
}

nonisolated public final class PinnedAnnexIO: AnnexIO, Sendable {
    private let session: URLSession
    private let host: TrustedAnnexHost
    private let maximumResponseBytes: Int
    private let clientIdentity: AnnexClientIdentity?
    private let telemetry: AnnexTelemetry
    private let clock: AnnexClock
    public init(host: TrustedAnnexHost, clientIdentity: AnnexClientIdentity? = nil, maximumResponseBytes: Int = 16 * 1024 * 1024, telemetry: AnnexTelemetry = .shared,
                clock: AnnexClock = .live) {
        self.host = host
        self.clientIdentity = clientIdentity
        self.telemetry = telemetry
        self.clock = clock
        self.maximumResponseBytes = max(1, maximumResponseBytes)
        let config = Self.configuration()
        session = URLSession(configuration: config, delegate: AnnexPinnedSessionDelegate(host: host, clientIdentity: clientIdentity, telemetry: telemetry), delegateQueue: nil)
    }
    static func configuration(requestTimeout: TimeInterval = 30, resourceTimeout: TimeInterval = 60) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        return config
    }
    /// Active socket leases defer this invalidation until native task completion.
    deinit { session.invalidateAndCancel() }
    private func validate(_ request: URLRequest, scheme: String) throws {
        guard let url = request.url, url.scheme == scheme, host.endpoint.matches(host: url.host, port: url.port),
              url.user == nil, url.password == nil else {
            throw AnnexTransportError.invalidEndpoint
        }
    }
    private func prepareRequest(_ request: URLRequest, scheme: String) throws -> URLRequest {
        try validate(request, scheme: scheme)
        var request = request
        // Pairing has local spans only; authenticated API traffic carries context.
        telemetry.inject(into: &request, span: request.value(forHTTPHeaderField: "Authorization") == nil ? nil : AnnexTelemetry.current)
        return request
    }
    public func perform(_ request: URLRequest) async throws -> AnnexHTTPResponse { try await perform(request, maximumBytes: maximumResponseBytes) }
    public func perform(_ request: URLRequest, maximumBytes: Int) async throws -> AnnexHTTPResponse {
        try await performBounded(request, limit: min(maximumResponseBytes, max(1, maximumBytes)))
    }
    public func performContent(_ request: URLRequest, maximumBytes: Int) async throws -> AnnexHTTPResponse {
        try await perform(request, maximumBytes: maximumBytes)
    }
    /// Dedicated streaming admission. Ordinary REST and WebSocket budgets remain unchanged.
    public func performArtifactAsset(_ request: URLRequest, maximumBytes: Int) async throws -> AnnexHTTPResponse {
        try await performBounded(request, limit: min(AnnexAgentArtifact.caps.snapshotBytes, max(1, maximumBytes)))
    }
    public func performFullEvent(_ request: URLRequest, maximumBytes: Int) async throws -> AnnexHTTPResponse {
        try await performBounded(request, limit: min(AnnexFullEvent.maximumBytes, max(1, maximumBytes)), fullEvent: true)
    }
    private func performBounded(_ request: URLRequest, limit: Int, fullEvent: Bool = false) async throws -> AnnexHTTPResponse {
        let operationDiagnostic = AnnexTelemetry.current
        return try await telemetry.measure(.http) {
            var request = try prepareRequest(request, scheme: "https")
            let diagnostic = AnnexTelemetry.current
            // Body size, not on-the-wire bytes: a GET records zero even when sent.
            diagnostic?.number(.requestBytes, Double(request.httpBody?.count ?? 0))
            let delegate = AnnexPinnedSessionDelegate(host: host, clientIdentity: clientIdentity, diagnostic: diagnostic, telemetry: telemetry, operationDiagnostic: operationDiagnostic)
            do {
                let download = AnnexPinnedDownload(trust: delegate, maximumBytes: limit)
                let (body, http): (Data, HTTPURLResponse)
                if fullEvent {
                    request.timeoutInterval = 300
                    let session = URLSession(configuration: Self.configuration(requestTimeout: 300, resourceTimeout: 300), delegate: delegate, delegateQueue: nil)
                    defer { session.invalidateAndCancel() }
                    (body, http) = try await download.perform(request, in: session)
                } else {
                    (body, http) = try await download.perform(request, in: session)
                }
                try Task.checkCancellation()
                diagnostic?.number(.statusCode, Double(http.statusCode))
                diagnostic?.number(.responseBytes, Double(body.count))
                if let parent = http.value(forHTTPHeaderField: "traceparent"),
                   let context = AnnexTraceContext(traceparent: parent, tracestate: http.value(forHTTPHeaderField: "tracestate")),
                   context.belongsToRequest(request.value(forHTTPHeaderField: "traceparent")) {
                    let received = telemetry.begin(.response, parent: diagnostic, remoteParent: context)
                    received.number(.statusCode, Double(http.statusCode)); received.end()
                }
                if http.statusCode >= 400 { diagnostic?.fail(http.statusCode >= 500 ? .server : http.statusCode == 401 ? .authentication : http.statusCode == 403 ? .forbidden : .rejected) }
                let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }.map { max(0, $0) }
                var result = AnnexHTTPResponse(status: http.statusCode, data: body, retryAfter: retryAfter, contentType: http.value(forHTTPHeaderField: "Content-Type"), etag: http.value(forHTTPHeaderField: "ETag"))
                result.outputSequence = http.value(forHTTPHeaderField: "x-clubhouse-output-seq").flatMap(Int64.init)
                result.ptyColumns = http.value(forHTTPHeaderField: "x-clubhouse-pty-cols").flatMap(Int.init)
                result.ptyRows = http.value(forHTTPHeaderField: "x-clubhouse-pty-rows").flatMap(Int.init)
                if clientIdentity != nil { result.serverClient = AnnexPeerClientInfo.header(http.value(forHTTPHeaderField: "X-Clubhouse-Server")) }
                return result
            } catch {
                throw delegate.connectionFailure.classify(error)
            }

        }
    }
    /// A held socket keeps the pinned session, including its client identity, alive through
    /// native close or task completion. Callers must close their sockets when unpairing.
    public func openWebSocket(_ request: URLRequest) async throws -> any AnnexWebSocket {
        return try await telemetry.measure(.websocket) {
            let request = try prepareRequest(request, scheme: "wss")
            let task = session.webSocketTask(with: request)
            let delegate = AnnexPinnedSessionDelegate(host: host, clientIdentity: clientIdentity, diagnostic: AnnexTelemetry.current, telemetry: telemetry, socketOwner: AnnexWebSocketOwnerLease(self))
            task.delegate = delegate
            task.maximumMessageSize = maximumResponseBytes
            task.resume()
            return URLSessionAnnexWebSocket(task: task, delegate: delegate, telemetry: telemetry, clock: clock)
        }
    }
}

nonisolated private final class URLSessionAnnexWebSocket: AnnexWebSocket, Sendable {
    /// A pong slower than this is recorded as a span; faster ones are only counted.
    static let slowPingMs = 1000.0
    let task: URLSessionWebSocketTask
    private let delegate: AnnexPinnedSessionDelegate
    private let telemetry: AnnexTelemetry
    private let clock: AnnexClock
    init(task: URLSessionWebSocketTask, delegate: AnnexPinnedSessionDelegate, telemetry: AnnexTelemetry, clock: AnnexClock) {
        self.task = task; self.delegate = delegate; self.telemetry = telemetry; self.clock = clock
    }
    // If the wrapper is abandoned, finish its native task so the delegate can release the lease.
    deinit { task.cancel(with: .goingAway, reason: nil) }
    func receive() async throws -> Data {
        do {
            switch try await task.receive() {
            case .data(let bytes): return bytes
            case .string(let text): return Data(text.utf8)
            @unknown default: throw AnnexTransportError.malformedResponse
            }
        } catch {
            let error = delegate.connectionFailure.classify(error)
            // URLSession enforces maximumMessageSize before returning a message and
            // sends close 1009. On Darwin its receive error is POSIX EMSGSIZE.
            if task.closeCode.rawValue == 4401, task.closeReason.flatMap({ String(data: $0, encoding: .utf8) }) == "peer_not_paired" {
                throw AnnexTransportError.rejected(status: 401, code: "peer_not_paired")
            }
            let failure = error as NSError
            if failure.domain == NSPOSIXErrorDomain, failure.code == Int(EMSGSIZE) {
                let diagnostic = telemetry.begin(.websocket)
                diagnostic.number(.webSocketMessageLimitBytes, Double(task.maximumMessageSize))
                diagnostic.fail(.tooLarge); diagnostic.end()
                throw AnnexTransportError.responseTooLarge
            }
            throw error
        }
    }
    func send(_ data: Data) async throws {
        guard let text = String(data: data, encoding: .utf8) else { throw AnnexTransportError.malformedResponse }
        do { try await task.send(.string(text)) }
        catch { throw delegate.connectionFailure.classify(error) }
    }
    func ping() async throws { try await ping(timeout: .seconds(10), closesUnanswered: true) }
    func ping(timeout: Duration) async throws { try await ping(timeout: timeout, closesUnanswered: false) }
    private func ping(timeout: Duration, closesUnanswered: Bool) async throws {
        // Counted, not one span per ping: only failed or slow pings reach the ring.
        return try await telemetry.measureRoutine(.ping, slowMs: Self.slowPingMs) {
            let completion = AnnexPingCompletion()
            let deadline = Task { [clock] in
                do {
                    try await clock.sleep(timeout)
                    completion.resolve(.failure(URLError(.timedOut)))
                    if closesUnanswered { close() }
                } catch { }
            }
            defer { deadline.cancel() }
            do {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        completion.install(continuation)
                        task.sendPing { error in
                            completion.resolve(error.map { .failure($0) } ?? .success(()))
                        }
                    }
                } onCancel: {
                    completion.resolve(.failure(CancellationError()))
                    if closesUnanswered { close() }
                }
            } catch {
                throw delegate.connectionFailure.classify(error)
            }

        }
    }
    func close() {
        #if DEBUG
        let trace = telemetry.begin(.websocket)
        trace.event(.socketCancelStarted)
        #endif
        task.cancel(with: .goingAway, reason: nil)
        #if DEBUG
        trace.event(.socketCancelCompleted)
        trace.number(.webSocketTaskState, Double(task.state.rawValue))
        trace.end()
        #endif
    }
}

/// Races timeout, callback and cancellation without double-resuming or relying
/// on URLSession to invoke a callback after the task has already been closed.
nonisolated final class AnnexPingCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?
    func install(_ continuation: CheckedContinuation<Void, Error>) {
        let ready: Result<Void, Error>? = lock.withLock {
            if let result { return result }
            self.continuation = continuation
            return nil as Result<Void, Error>?
        }
        if let ready { continuation.resume(with: ready) }
    }
    func resolve(_ result: Result<Void, Error>) {
        let waiting = lock.withLock {
            guard self.result == nil else { return nil as CheckedContinuation<Void, Error>? }
            self.result = result
            let waiting = continuation; continuation = nil
            return waiting
        }
        waiting?.resume(with: result)
    }
}
