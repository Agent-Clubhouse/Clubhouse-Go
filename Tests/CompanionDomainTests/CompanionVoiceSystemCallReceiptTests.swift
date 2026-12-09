import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// #1073: the CallKit start receipt carries only fixed labels and numbers into the local diagnostics log.
@Suite @MainActor struct CompanionVoiceSystemCallReceiptTests {
    private func exported(_ telemetry: AnnexTelemetry) throws -> String {
        String(decoding: try telemetry.exportJSON(), as: UTF8.self)
    }

    @Test func anUnknownErrorDomainIsNeverLoggedVerbatim() throws {
        let telemetry = AnnexTelemetry(); telemetry.setEnabled(true)
        let secretDomain = "com.example.mason-macbook.private-domain"
        let error = NSError(domain: secretDomain, code: 4242, userInfo: [
            NSLocalizedDescriptionKey: "Couldn't reach Mason's MacBook Pro at 10.0.0.7",
            "session": "mock-session-1",
        ])
        var receipt = CompanionSystemCallReceipt(telemetry: telemetry)
        receipt.reached(.requested)
        receipt.fellBack(.requestRejected, error: error)
        #expect(receipt.summary.error == CompanionSystemCallError(label: .unknown, code: 4242))
        let json = try exported(telemetry)
        for secret in [secretDomain, "example", "mason", "Mason", "MacBook", "10.0.0.7", "mock-session-1", "Couldn't"] {
            #expect(!json.contains(secret), "\(secret) leaked")
        }
        #expect(json.contains(AnnexDiagnosticEvent.callKitErrorUnknown.rawValue))
        #expect(json.contains(AnnexDiagnosticEvent.callKitFallbackRequestRejected.rawValue))
        let record = try #require(telemetry.snapshot().records.first { $0.operation == .voiceSystemCallStart })
        #expect(record.measurements[AnnexDiagnosticNumber.errorCode.rawValue] == 4242)
        for field in receipt.summary.fields { #expect(!field.contains("example"), "\(field)") }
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

    @Test func aRejectionNamesTheCallKitReasonAndANegativeCodeKeepsItsSign() throws {
        let telemetry = AnnexTelemetry(); telemetry.setEnabled(true)
        var rejected = CompanionSystemCallReceipt(telemetry: telemetry)
        rejected.fellBack(.requestRejected, error: NSError(domain: "com.apple.CallKit.error.requesttransaction", code: 1))
        var category = CompanionSystemCallReceipt(telemetry: telemetry)
        category.fellBack(.prepareCategoryFailed, error: NSError(domain: "NSOSStatusErrorDomain", code: -50))
        let records = telemetry.snapshot().records.filter { $0.operation == .voiceSystemCallStart }
        #expect(records.count == 2)
        let first = try #require(records.first)
        #expect(first.events.contains(AnnexDiagnosticEvent.callKitUnentitled.rawValue))
        #expect(first.events.contains(AnnexDiagnosticEvent.callKitErrorRequestTransaction.rawValue))
        #expect(first.measurements[AnnexDiagnosticNumber.errorCode.rawValue] == 1)
        let second = try #require(records.last)
        #expect(second.measurements[AnnexDiagnosticNumber.errorCode.rawValue] == 50)
        #expect(second.measurements[AnnexDiagnosticNumber.errorCodeNegative.rawValue] == 1)
        #expect(second.events.contains(AnnexDiagnosticEvent.callKitFallbackPrepareCategoryFailed.rawValue))
        #expect(rejected.summary.attempt + 1 == category.summary.attempt, "attempts count up")
    }

    @Test func aConnectedStartKeepsItsStagesAndIgnoresLateFallbacks() {
        let telemetry = AnnexTelemetry(); telemetry.setEnabled(true)
        var receipt = CompanionSystemCallReceipt(telemetry: telemetry)
        for stage in CompanionSystemCallStage.allCases { receipt.reached(stage) }
        receipt.succeeded()
        receipt.fellBack(.cancelled, error: nil)
        #expect(receipt.summary.fallback == nil)
        #expect(receipt.summary.stages == CompanionSystemCallStage.allCases)
        #expect(CompanionSystemCallReceipt.last == receipt.summary)
        #expect(telemetry.snapshot().records.filter { $0.operation == .voiceSystemCallStart }.count == 1)
    }
}
