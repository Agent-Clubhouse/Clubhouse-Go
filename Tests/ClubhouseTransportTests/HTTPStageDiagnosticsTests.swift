import Foundation
import Testing
@testable import ClubhouseTransport

private final class StageTransaction: URLSessionTaskTransactionMetrics, @unchecked Sendable {
    let completed: Int
    init(_ completed: Int) { self.completed = completed; super.init() }
    private var date: Date { Date(timeIntervalSince1970: 100) }
    override var request: URLRequest { URLRequest(url: URL(string: "https://private-fixture.invalid/secret-path?token=secret-value")!) }
    override var response: URLResponse? { HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["X-Private": "secret-header"]) }
    override var domainLookupEndDate: Date? { completed >= 1 ? date : nil }
    override var connectEndDate: Date? { completed >= 2 ? date : nil }
    override var secureConnectionEndDate: Date? { completed >= 3 ? date : nil }
    override var requestEndDate: Date? { completed >= 4 ? date : nil }
    override var responseStartDate: Date? { completed >= 5 ? date : nil }
    override var isReusedConnection: Bool { completed == -1 }
}
private final class StageMetrics: URLSessionTaskMetrics, @unchecked Sendable {
    let transactions: [URLSessionTaskTransactionMetrics]
    init(_ completed: Int) { transactions = [StageTransaction(completed)]; super.init() }
    override var transactionMetrics: [URLSessionTaskTransactionMetrics] { transactions }
}
private final class FailedStageTask: URLSessionTask, @unchecked Sendable {
    override var error: Error? { URLError(.timedOut) }
}

@Test(arguments: 0...5) func httpStageDiagnosticsRecordCompletedStages(completed: Int) throws {
    let telemetry = AnnexTelemetry(); telemetry.setEnabled(true)
    let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 4321),
        verifiedHostID: "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
        verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
    let http = telemetry.begin(.http)
    let delegate = AnnexPinnedSessionDelegate(host: host, clientIdentity: nil, diagnostic: http, telemetry: telemetry)
    http.fail(.timeout); http.end() // Native metrics may arrive after the caller's span ends.
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    delegate.urlSession(session, task: FailedStageTask(), didFinishCollecting: StageMetrics(completed))
    let record = try #require(telemetry.snapshot().records.first { $0.operation == .httpTiming })
    let stages = ["dnsCompleted", "connectCompleted", "tlsCompleted", "requestSent", "responseStarted"]
    for (index, stage) in stages.enumerated() { #expect(record.measurements[stage] == (completed > index ? 1 : 0)) }
    #expect(record.parentID == telemetry.snapshot().records.first { $0.operation == .http }?.id)
    #expect(record.failure == .timeout)
    #expect(record.measurements["connectionReused"] == 0)
    let exported = String(decoding: try telemetry.exportJSON(), as: UTF8.self)
    for privateValue in ["127.0.0.1", "private-fixture.invalid", "secret-path", "secret-value", "secret-header"] {
        #expect(!exported.contains(privateValue))
    }
}

@Test func httpStageDiagnosticsDistinguishReusedConnection() throws {
    let telemetry = AnnexTelemetry(); telemetry.setEnabled(true)
    let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 4321),
        verifiedHostID: "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
        verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
    let identity = telemetry.begin(.identity)
    let http = telemetry.begin(.http, parent: identity)
    let delegate = AnnexPinnedSessionDelegate(host: host, clientIdentity: nil, diagnostic: http, telemetry: telemetry, operationDiagnostic: identity)
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    delegate.urlSession(session, task: FailedStageTask(), didFinishCollecting: StageMetrics(-1))
    http.end(); identity.end()
    let record = try #require(telemetry.snapshot().records.first { $0.operation == .httpTiming })
    #expect(record.measurements["connectionReused"] == 1)
    #expect(record.measurements["dnsCompleted"] == 0)
    for operation in [AnnexDiagnosticOperation.http, .identity] {
        let parent = try #require(telemetry.snapshot().records.first { $0.operation == operation })
        #expect(parent.measurements["connectionReused"] == 1)
    }
}

#if os(macOS)
@Test(.timeLimit(.minutes(1))) func httpStageDiagnosticsObserveNativeTimeoutAfterSendingGET() async throws {
    let process = try FixtureProcess(arguments: [
        "node", try #require(Bundle.module.url(forResource: "tls-server", withExtension: "mjs", subdirectory: "Fixtures")).path
    ])
    try await process.stopping {
        struct Fixture: Decodable { let port: UInt16; let pin: String }
        let fixture = try JSONDecoder().decode(Fixture.self, from: await process.readLine())
        let endpoint = try AnnexEndpoint(host: "127.0.0.1", port: fixture.port)
        let host = try TrustedAnnexHost(endpoint: endpoint,
            verifiedHostID: "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
            verifiedCertificatePin: AnnexCertificatePin(sha256: fixture.pin))
        let telemetry = AnnexTelemetry(); telemetry.setEnabled(true)
        let (records, sink) = AsyncStream<AnnexDiagnosticRecord>.makeStream()
        let token = telemetry.observeRecords { sink.yield($0) }
        defer { telemetry.removeRecordObserver(token); sink.finish() }
        let io = PinnedAnnexIO(host: host, clientIdentity: try await ephemeralIdentity(), telemetry: telemetry)
        let identity = telemetry.begin(.identity)
        try await AnnexTelemetry.$current.withValue(identity) {
            var request = URLRequest(url: try endpoint.url(path: ["stall"]))
            request.timeoutInterval = 1 // Test fixture only; product timeouts are unchanged.
            do { _ = try await io.perform(request); Issue.record("Expected timeout") }
            catch { #expect((error as? URLError)?.code == .timedOut); identity.fail(error) }
        }
        identity.end()
        for await record in records where record.operation == .httpTiming {
            #expect(record.measurements["connectCompleted"] == 1)
            #expect(record.measurements["tlsCompleted"] == 1)
            #expect(record.measurements["requestSent"] == 1)
            #expect(record.measurements["responseStarted"] == 0)
            #expect(record.failure == .timeout)
            let http = try #require(telemetry.snapshot().records.first { $0.operation == .http })
            #expect(http.measurements["requestBytes"] == 0, "A GET can be sent with zero body bytes")
            #expect(record.parentID == http.id)
            break
        }
    }
}
#endif
