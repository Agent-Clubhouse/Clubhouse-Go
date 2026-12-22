import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// #1073: the CallKit start receipt carries only fixed labels and numbers, and lives only in the local in-memory
/// receipt log: never in AnnexTelemetry, the reviewed export, the tracing collector or developer feedback.
@Suite(.serialized) @MainActor struct CompanionVoiceSystemCallReceiptTests {
    private static let secretDomain = "com.example.mason-macbook.private-domain"
    private static let secrets = [secretDomain, "example", "mason", "Mason", "MacBook", "10.0.0.7", "mock-session-1", "Couldn't"]

    private func secretError() -> NSError {
        NSError(domain: Self.secretDomain, code: 4242, userInfo: [
            NSLocalizedDescriptionKey: "Couldn't reach Mason's MacBook Pro at 10.0.0.7",
            "session": "mock-session-1",
        ])
    }

    @Test func anUnknownErrorDomainIsNeverLoggedVerbatim() throws {
        var receipt = CompanionSystemCallReceipt()
        receipt.reached(.requested)
        receipt.fellBack(.requestRejected, error: secretError())
        #expect(receipt.summary.error == CompanionSystemCallError(label: .unknown, code: 4242))
        let logged = try #require(CompanionSystemCallReceiptLog.last)
        #expect(logged == receipt.summary)
        let text = (logged.fields + [logged.readout]).joined(separator: "\n")
        for secret in Self.secrets { #expect(!text.contains(secret), "\(secret) leaked") }
        #expect(text.contains("error=unknown"))
        #expect(text.contains("code=4242"))
        #expect(logged.readout.contains("refused · unknown · code 4242"), "\(logged.readout)")
    }

    /// The receipt never reaches the channels that leave the phone, nor the export the person reviews and shares.
    @Test func theReceiptIsInNeitherTheExportTheCollectorNorFeedback() throws {
        let telemetry = AnnexTelemetry.shared
        let wasEnabled = telemetry.isEnabled
        if !wasEnabled { telemetry.setEnabled(true) }
        defer { if !wasEnabled { telemetry.setEnabled(false) } }
        let recorded = LockedRecords()
        let token = telemetry.observeRecords { recorded.append($0) }
        defer { telemetry.removeRecordObserver(token) }

        var rejected = CompanionSystemCallReceipt()
        rejected.reached(.requested)
        rejected.fellBack(.requestRejected, error: NSError(domain: "com.apple.CallKit.error.requesttransaction", code: 1))
        var unknown = CompanionSystemCallReceipt()
        unknown.fellBack(.prepareCategoryFailed, error: secretError())
        var connected = CompanionSystemCallReceipt()
        for stage in CompanionSystemCallStage.allCases { connected.reached(stage) }
        connected.succeeded()

        let markers = ["requestRejected", "prepareCategoryFailed", "notRegistered", "requestTransaction", "unentitled",
                       "callKit", "CallKit", "didActivate", "audioPrepared", "attempt=", "Start "] + Self.secrets
        // The reviewed diagnostic export.
        let export = String(decoding: try telemetry.exportJSON(), as: UTF8.self)
        // The tracing collector (OTLP) payload, built from every retained record.
        let otlp = String(decoding: try AnnexOTLPJSON.encode(telemetry.snapshot().records), as: UTF8.self)
        // What each record adds to the developer feedback diagnostics.
        let feedback = String(describing: telemetry.snapshot().records.map(AnnexFeedbackDiagnostics.fields))
        for (name, payload) in [("export", export), ("otlp", otlp), ("feedback", feedback)] {
            for marker in markers { #expect(!payload.contains(marker), "\(marker) in \(name)") }
        }
        // Nothing the receipt did produced a diagnostics record of its own.
        for record in recorded.all {
            let text = ([record.operation.rawValue] + record.events + Array(record.measurements.keys)).joined(separator: " ")
            for marker in markers { #expect(!text.contains(marker), "\(marker) in a telemetry record") }
        }
        #expect(CompanionSystemCallReceiptLog.entries.suffix(3).map(\.attempt) == [rejected, unknown, connected].map(\.summary.attempt))
    }

    @Test func knownDomainsMapToFixedLabelsWithTheirCodes() {
        let cases: [(String, Int, CompanionSystemCallError.Label)] = [
            ("com.apple.CallKit.error.requesttransaction", 1, .requestTransaction),
            ("com.apple.CallKit.error.requesttransaction", 2, .requestTransaction),
            ("com.apple.CallKit.error.requesttransaction", 6, .requestTransaction),
            ("com.apple.CallKit.error", 0, .callKit),
            ("com.apple.coreaudio.avfaudio", 561_017_449, .audioSession),
            ("NSOSStatusErrorDomain", -50, .osStatus),
            ("NSURLErrorDomain", -1009, .unknown),
        ]
        for (domain, code, label) in cases {
            let mapped = CompanionSystemCallError(NSError(domain: domain, code: code))
            #expect(mapped == CompanionSystemCallError(label: label, code: code), "\(domain)")
        }
        #expect(CompanionSystemCallError(label: .requestTransaction, code: 1).transactionCode == .unentitled)
        #expect(CompanionSystemCallError(label: .requestTransaction, code: 2).transactionCode == .unknownCallProvider)
        #expect(CompanionSystemCallError(label: .requestTransaction, code: 6).transactionCode == .invalidAction)
        #expect(CompanionSystemCallError(label: .callKit, code: 1).transactionCode == nil)
    }

    @Test func theReadoutNamesTheReasonInFixedWords() {
        var rejected = CompanionSystemCallReceipt()
        rejected.fellBack(.requestRejected, error: NSError(domain: "com.apple.CallKit.error.requesttransaction", code: 1))
        #expect(rejected.summary.readout.hasPrefix("Start \(rejected.summary.attempt): refused · CallKit request · code 1 (unentitled) · "),
                "\(rejected.summary.readout)")
        var category = CompanionSystemCallReceipt()
        category.fellBack(.prepareCategoryFailed, error: NSError(domain: "NSOSStatusErrorDomain", code: -50))
        #expect(category.summary.readout.contains("audio setup failed · OSStatus · code -50"), "\(category.summary.readout)")
        var timedOut = CompanionSystemCallReceipt()
        timedOut.reached(.requested)
        timedOut.fellBack(.timeout)
        #expect(timedOut.summary.readout.contains("timed out · reached requested"), "\(timedOut.summary.readout)")
        var live = CompanionSystemCallReceipt()
        live.reached(.connected)
        #expect(live.summary.readout.hasSuffix("in progress · reached connected"), "\(live.summary.readout)")
        live.succeeded()
        #expect(live.summary.readout.contains("system call · registered"))
        #expect(rejected.summary.attempt + 1 == category.summary.attempt, "attempts count up")
    }

    @Test func aConnectedStartKeepsItsStagesAndIgnoresLateFallbacks() {
        var receipt = CompanionSystemCallReceipt()
        for stage in CompanionSystemCallStage.allCases { receipt.reached(stage) }
        receipt.succeeded()
        receipt.fellBack(.cancelled)
        #expect(receipt.summary.fallback == nil)
        #expect(receipt.summary.stages == CompanionSystemCallStage.allCases)
        #expect(CompanionSystemCallReceiptLog.last == receipt.summary)
    }

    @Test func theLogKeepsOnlyTheLastEight() {
        for _ in 0..<(CompanionSystemCallReceiptLog.capacity + 3) {
            var receipt = CompanionSystemCallReceipt()
            receipt.fellBack(.cancelled)
        }
        #expect(CompanionSystemCallReceiptLog.entries.count == CompanionSystemCallReceiptLog.capacity)
        let attempts = CompanionSystemCallReceiptLog.entries.map(\.attempt)
        #expect(attempts == attempts.sorted())
    }
}

private final class LockedRecords: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [AnnexDiagnosticRecord] = []
    func append(_ record: AnnexDiagnosticRecord) { lock.withLock { records.append(record) } }
    var all: [AnnexDiagnosticRecord] { lock.withLock { records } }
}
