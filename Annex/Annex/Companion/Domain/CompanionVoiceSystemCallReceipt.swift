import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// A nonsecret receipt for one voice call's start through the system call UI (#1073, #1040), written to the
/// existing local diagnostics log (`AnnexTelemetry`) under its storage and consent rules. It records only fixed
/// stage and fallback labels, the attempt ordinal, elapsed times and a rejecting error's mapped domain label and
/// numeric code. Never call UUIDs, handles, host, agent, person, session, network or SDP data, and never an
/// error's domain string, localized text or userInfo.
nonisolated enum CompanionSystemCallStage: String, CaseIterable, Sendable {
    case requested, accepted, startAction, audioPrepared, fulfilled, didActivate, connected, registered

    var event: AnnexDiagnosticEvent {
        switch self {
        case .requested: .callKitRequested
        case .accepted: .callKitAccepted
        case .startAction: .callKitStartAction
        case .audioPrepared: .callKitAudioPrepared
        case .fulfilled: .callKitFulfilled
        case .didActivate: .callKitDidActivate
        case .connected: .callKitConnected
        case .registered: .callKitRegistered
        }
    }
}

/// Why a start fell back to the in-app-only path, or why the system call ended before it connected.
nonisolated enum CompanionSystemCallFallback: String, CaseIterable, Sendable {
    /// The system rejected the start transaction (see the error label and code).
    case requestRejected
    /// The system never performed the start action in time.
    case timeout
    /// The start action arrived but the call wasn't in a state to configure audio.
    case prepareGuardRejected
    /// Configuring the voice-chat audio category failed inside the start action.
    case prepareCategoryFailed
    /// The call ended (or a newer start replaced this one) before the system started it.
    case cancelled
    /// The system dropped every call (its call service restarted).
    case reset
    /// The start reported success, but the system's call list shows no outgoing call.
    case notRegistered

    var event: AnnexDiagnosticEvent {
        switch self {
        case .requestRejected: .callKitFallbackRequestRejected
        case .timeout: .callKitFallbackTimeout
        case .prepareGuardRejected: .callKitFallbackPrepareGuardRejected
        case .prepareCategoryFailed: .callKitFallbackPrepareCategoryFailed
        case .cancelled: .callKitFallbackCancelled
        case .reset: .callKitFallbackReset
        case .notRegistered: .callKitFallbackNotRegistered
        }
    }
}

/// A rejecting error, reduced to an allowlisted domain label and its numeric code. Any other domain is `unknown`.
nonisolated struct CompanionSystemCallError: Equatable, Sendable {
    enum Label: String, CaseIterable, Sendable {
        /// `CXErrorDomainRequestTransaction`: the system refused a requested transaction.
        case requestTransaction
        /// `CXErrorDomain`.
        case callKit
        /// AVAudioSession / AVFAudio errors.
        case audioSession
        /// `NSOSStatusErrorDomain` (Core Audio status codes).
        case osStatus
        case unknown

        var event: AnnexDiagnosticEvent {
            switch self {
            case .requestTransaction: .callKitErrorRequestTransaction
            case .callKit: .callKitErrorCallKit
            case .audioSession: .callKitErrorAudioSession
            case .osStatus: .callKitErrorOSStatus
            case .unknown: .callKitErrorUnknown
            }
        }
    }

    /// The only domain strings that map to a named label. Compared, never stored or logged.
    static let knownDomains: [String: Label] = [
        "com.apple.CallKit.error.requesttransaction": .requestTransaction,
        "com.apple.CallKit.error": .callKit,
        "com.apple.coreaudio.avfaudio": .audioSession,
        "AVFoundationErrorDomain": .audioSession,
        "NSOSStatusErrorDomain": .osStatus,
    ]

    /// `CXErrorCodeRequestTransactionError` values (CXError.h).
    enum TransactionCode: Int {
        case unentitled = 1, unknownCallProvider = 2, invalidAction = 6
        var event: AnnexDiagnosticEvent {
            switch self {
            case .unentitled: .callKitUnentitled
            case .unknownCallProvider: .callKitUnknownCallProvider
            case .invalidAction: .callKitInvalidAction
            }
        }
    }

    let label: Label
    let code: Int

    init(label: Label, code: Int) { self.label = label; self.code = code }

    init(_ error: Error) {
        let ns = error as NSError
        label = Self.knownDomains[ns.domain] ?? .unknown
        code = ns.code
    }

    var transactionCode: TransactionCode? { label == .requestTransaction ? TransactionCode(rawValue: code) : nil }
}

/// The receipt for one start attempt. Stages and the outcome go to one diagnostics span that ends when the call
/// connects, falls back or ends, so it stays in the local log after the call for export.
@MainActor struct CompanionSystemCallReceipt {
    /// Start attempts in this process: 1 for the first call after launch.
    private static var attempts = 0
    /// The most recent receipt's fixed summary, kept after the call (in memory only) for hosted tests and debugging.
    private(set) static var last: Summary?

    struct Summary: Equatable, Sendable {
        var attempt: Int
        var stages: [CompanionSystemCallStage] = []
        var fallback: CompanionSystemCallFallback?
        var error: CompanionSystemCallError?
        var elapsedMs: Double = 0

        /// Every string this summary can produce: only enum labels and numbers.
        var fields: [String] {
            var fields = ["attempt=\(attempt)"] + stages.map { "stage=\($0.rawValue)" }
            if let fallback { fields.append("fallback=\(fallback.rawValue)") }
            if let error { fields.append("error=\(error.label.rawValue)"); fields.append("code=\(error.code)") }
            return fields
        }
    }

    private let span: AnnexDiagnosticSpan
    private(set) var summary: Summary
    private(set) var isFinished = false

    init(telemetry: AnnexTelemetry = .shared) {
        Self.attempts += 1
        span = telemetry.begin(.voiceSystemCallStart, parent: nil)
        span.number(.attempt, Double(Self.attempts))
        summary = Summary(attempt: Self.attempts)
        Self.last = summary
    }

    mutating func reached(_ stage: CompanionSystemCallStage) {
        guard !isFinished, !summary.stages.contains(stage) else { return }
        summary.stages.append(stage)
        span.event(stage.event)
        Self.last = summary
    }

    /// The call connected through the system call UI: the receipt is complete.
    mutating func succeeded() {
        guard !isFinished else { return }
        finish()
    }

    mutating func fellBack(_ reason: CompanionSystemCallFallback, error: Error? = nil) {
        fellBack(reason, error: error.map(CompanionSystemCallError.init))
    }

    mutating func fellBack(_ reason: CompanionSystemCallFallback, error: CompanionSystemCallError?) {
        guard !isFinished else { return }
        summary.fallback = reason
        span.event(reason.event)
        if let error {
            summary.error = error
            span.event(error.label.event)
            if let named = error.transactionCode { span.event(named.event) }
            span.number(.errorCode, Double(abs(error.code)))
            if error.code < 0 { span.number(.errorCodeNegative, 1) }
        }
        span.fail(reason == .timeout ? .timeout : reason == .cancelled ? .cancelled : .rejected)
        finish()
    }

    private mutating func finish() {
        isFinished = true
        summary.elapsedMs = span.elapsedMs
        span.number(.durationMs, summary.elapsedMs)
        span.end()
        Self.last = summary
    }
}
