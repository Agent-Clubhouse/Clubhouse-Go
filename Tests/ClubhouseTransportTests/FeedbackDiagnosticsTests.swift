import Foundation
import Testing
@testable import ClubhouseTransport

/// Framebriar's own suite covers the excerpt's window, counts, size limits and trimming.
struct FeedbackDiagnosticsTests {
    @Test func aRecordContributesOnlyAllowlistedFields() throws {
        let owner = UUID(), source = AnnexTelemetry()
        source.setEnrolledCapture(true, owner: owner) // local Connection diagnostics remains Off
        let attempt = UUID(), connection = UUID()
        let failure = source.begin(.websocket)
        failure.identifier(.connectionID, connection); failure.identifier(.connectionAttemptID, attempt)
        failure.identifier(.peerInstanceID, UUID()) // not in diagnostics v1's closed attrs
        failure.fail(.connection); failure.number(.requestBytes, 40); failure.number(.connectMs, 12)
        failure.number(.dnsMs, 3); failure.end()
        let record = try #require(source.snapshot().records.first)
        #expect(AnnexFeedbackDiagnostics.fields(of: record) == .init(
            failure: "closed", numbers: ["requestBytes": 40, "connectMs": 12],
            identifiers: ["connectionId": connection.uuidString.lowercased(), "attemptId": attempt.uuidString.lowercased()], dropped: 2))
    }

    @Test func everyFailureHasAnExplicitMapping() {
        let expected: [AnnexDiagnosticFailure: String] = [
            .cancelled: "cancelled", .abandoned: "cancelled", .timeout: "timeout", .offline: "offline", .dns: "dns",
            .connection: "closed", .tls: "tls", .trust: "auth", .identity: "auth", .authentication: "auth", .forbidden: "auth",
            .invalidInput: "protocol", .malformed: "protocol", .tooLarge: "oversize", .overflow: "overflow",
            .unsupported: "protocol", .busy: "busy", .conflict: "protocol", .outcomeUnknown: "unknown",
            .storage: "storage", .server: "server", .rejected: "protocol", .unknown: "unknown"
        ]
        for failure in AnnexDiagnosticFailure.allCases {
            #expect(AnnexFeedbackDiagnostics.failure(failure) == expected[failure])
        }
    }

    @Test func arbitraryStringsAndInvalidNumbersNeverBecomeFields() throws {
        let raw = AnnexDiagnosticRecord(serviceName: "private/path", serviceInstanceID: "person@example.test",
            identifiers: ["annex.connection.id": "person@example.test", "peer.service.instance.id": UUID().uuidString.lowercased(), "name": "secret prompt"],
            traceID: "trace", id: "span", parentID: nil, operation: .http, startedAt: Date(),
            durationMs: 1, spanKind: 3, failure: .malformed,
            measurements: ["statusCode": 999, "attempt": -1, "bytes": .nan], events: ["secret prompt"], eventOffsetsMs: [])
        #expect(AnnexFeedbackDiagnostics.fields(of: raw) == .init(failure: "protocol", dropped: 6))
    }
}

@Test func recordObserversAndCaptureOwnersCannotClobberEachOther() {
    let source = AnnexTelemetry()
    let older = UUID(), newer = UUID()
    let oldRecords = ObserverRecords(), newRecords = ObserverRecords(), debugRecords = ObserverRecords()
    let oldToken = source.observeRecords { oldRecords.add($0) }
    source.setEnrolledCapture(true, owner: older)
    let newToken = source.observeRecords { newRecords.add($0) }
    source.setEnrolledCapture(true, owner: newer)
    let debugToken = source.observeRecords { debugRecords.add($0) }
    defer { source.removeRecordObserver(debugToken) }
    source.record(.background)
    source.removeRecordObserver(oldToken); source.setEnrolledCapture(false, owner: older)
    source.record(.foreground)
    source.setEnabled(false) // local preference change must not remove observers
    source.record(.backoff)
    #expect(source.isEnabled)
    #expect(oldRecords.count == 1 && newRecords.count == 3 && debugRecords.count == 3)
    source.removeRecordObserver(newToken); source.setEnrolledCapture(false, owner: newer)
    #expect(!source.isEnabled)
}

private final class ObserverRecords: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [AnnexDiagnosticRecord] = []
    func add(_ value: AnnexDiagnosticRecord) { lock.withLock { values.append(value) } }
    var count: Int { lock.withLock { values.count } }
}
