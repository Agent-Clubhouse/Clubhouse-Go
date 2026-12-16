import Foundation
import ClubhouseTransport

/// In-memory delivery metadata only. The exact locally minted receipt travels
/// with its event, so duplicate server sequences or interleaved history reads
/// cannot attach a Store phase to a different incoming update.
extension CompanionEvent {
    var performanceReceipt: AnnexPerformanceReceipt? {
        switch self {
        case .timeline(_, _, _, _, _, let receipt), .upsert(_, _, _, let receipt),
             .textDelta(_, _, _, _, let receipt), .streamFinished(_, _, _, let receipt): receipt
        default: nil
        }
    }
    func recordingPerformance(_ receipt: AnnexPerformanceReceipt?) -> Self {
        guard let receipt else { return self }
        switch self {
        case .timeline(let target, let items, let sequence, let reset, let session, _):
            return .timeline(target, items: items, sequence: sequence, reset: reset, sessionID: session, diagnostics: receipt)
        case .upsert(let target, let item, let sequence, _): return .upsert(target, item, sequence: sequence, diagnostics: receipt)
        case .textDelta(let target, let id, let text, let sequence, _): return .textDelta(target, messageID: id, text: text, sequence: sequence, diagnostics: receipt)
        case .streamFinished(let target, let id, let sequence, _): return .streamFinished(target, messageID: id, sequence: sequence, diagnostics: receipt)
        default: return self
        }
    }
}
