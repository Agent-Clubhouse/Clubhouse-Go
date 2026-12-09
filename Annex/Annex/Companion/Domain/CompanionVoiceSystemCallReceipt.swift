import Foundation

/// A nonsecret receipt for one voice call's start through the system call UI (#1073, #1040). It lives only in
/// this process's memory (`CompanionSystemCallReceiptLog`, the last few attempts, read-only on the Diagnostics
/// screen) and is never written to `AnnexTelemetry`, the reviewed diagnostic export, the tracing collector or
/// developer feedback. It records only fixed stage and fallback labels, the attempt ordinal, elapsed times and a
/// rejecting error's mapped domain label and numeric code. Never call UUIDs, handles, host, agent, person,
/// session, network or SDP data, and never an error's domain string, localized text or userInfo.
nonisolated enum CompanionSystemCallStage: String, CaseIterable, Sendable {
    case requested, accepted, startAction, audioPrepared, fulfilled, didActivate, connected, registered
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

        var readout: String {
            switch self {
            case .requestTransaction: "CallKit request"
            case .callKit: "CallKit"
            case .audioSession: "audio session"
            case .osStatus: "OSStatus"
            case .unknown: "unknown"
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

/// The receipt for one start attempt. Every change is mirrored into the local in-memory log, so it stays readable
/// after the call (until the app quits).
@MainActor struct CompanionSystemCallReceipt {
    /// Start attempts in this process: 1 for the first call after launch.
    private static var attempts = 0

    struct Summary: Equatable, Sendable {
        var attempt: Int
        var stages: [CompanionSystemCallStage] = []
        var fallback: CompanionSystemCallFallback?
        var error: CompanionSystemCallError?
        var elapsedMs: Double = 0
        var isFinished = false

        /// Every string this summary can produce: only enum labels and numbers.
        var fields: [String] {
            var fields = ["attempt=\(attempt)"] + stages.map { "stage=\($0.rawValue)" }
            if let fallback { fields.append("fallback=\(fallback.rawValue)") }
            if let error { fields.append("error=\(error.label.rawValue)"); fields.append("code=\(error.code)") }
            return fields
        }

        /// One fixed line a person can read out or screenshot, e.g. "Start 2: refused · CallKit request · code 1
        /// (unentitled) · 84 ms". Built only from fixed words, enum labels and numbers.
        var readout: String {
            var parts: [String]
            switch fallback {
            case nil:
                if isFinished { parts = ["system call · registered"] }
                else { parts = ["in progress", "reached \(stages.last?.rawValue ?? "nothing")"] }
            case .requestRejected?: parts = ["refused"]
            case .timeout?: parts = ["timed out", "reached \(stages.last?.rawValue ?? "nothing")"]
            case .prepareGuardRejected?: parts = ["refused in start action"]
            case .prepareCategoryFailed?: parts = ["audio setup failed"]
            case .cancelled?: parts = ["ended before connecting", "reached \(stages.last?.rawValue ?? "nothing")"]
            case .reset?: parts = ["system reset"]
            case .notRegistered?: parts = ["connected, not in the system call list"]
            }
            if let error {
                parts.append(error.label.readout)
                parts.append("code \(error.code)" + (error.transactionCode.map { " (\($0))" } ?? ""))
            }
            if isFinished { parts.append("\(Int(elapsedMs.rounded())) ms") }
            return "Start \(attempt): " + parts.joined(separator: " · ")
        }
    }

    private let started = ContinuousClock.now
    private(set) var summary: Summary
    var isFinished: Bool { summary.isFinished }

    init() {
        Self.attempts += 1
        summary = Summary(attempt: Self.attempts)
        CompanionSystemCallReceiptLog.record(summary)
    }

    mutating func reached(_ stage: CompanionSystemCallStage) {
        guard !isFinished, !summary.stages.contains(stage) else { return }
        summary.stages.append(stage)
        CompanionSystemCallReceiptLog.record(summary)
    }

    /// The call connected through the system call UI: the receipt is complete.
    mutating func succeeded() {
        guard !isFinished else { return }
        finish()
    }

    mutating func fellBack(_ reason: CompanionSystemCallFallback, error: Error) {
        fellBack(reason, mapped: CompanionSystemCallError(error))
    }

    mutating func fellBack(_ reason: CompanionSystemCallFallback, mapped error: CompanionSystemCallError? = nil) {
        guard !isFinished else { return }
        summary.fallback = reason
        summary.error = error
        finish()
    }

    private mutating func finish() {
        summary.isFinished = true
        let elapsed = ContinuousClock.now - started
        summary.elapsedMs = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        CompanionSystemCallReceiptLog.record(summary)
    }
}

/// The local, process-only list of recent start receipts, newest last. Nothing reads it but the Diagnostics screen
/// and tests: no exporter, collector, feedback or crash path.
@MainActor enum CompanionSystemCallReceiptLog {
    static let capacity = 8
    private(set) static var entries: [CompanionSystemCallReceipt.Summary] = []

    static var last: CompanionSystemCallReceipt.Summary? { entries.last }

    static func record(_ summary: CompanionSystemCallReceipt.Summary) {
        if let index = entries.lastIndex(where: { $0.attempt == summary.attempt }) {
            entries[index] = summary
        } else {
            entries.append(summary)
            if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        }
    }
}
