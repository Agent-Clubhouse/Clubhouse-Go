#if DEBUG
import Foundation
/// A non-observable, opt-in hook for hosted rendering regressions. It never records transcript content.
@MainActor enum CompanionConversationBuildProbe {
    enum Kind: Equatable { case body, timeline }
    static var record: ((Kind, CompanionTarget) -> Void)?
    enum ChromeKind: Equatable { case composer, header }
    static var recordChrome: ((ChromeKind, CompanionTarget) -> Void)?
    static var recordMessage: ((String) -> Void)?
    /// Every physical transcript evaluation, including receipt-only redraws; source metadata only.
    static var recordTimelineFrame: ((ObjectIdentifier, CompanionTarget, UUID, [CompanionDeferredMarkdown.Input.Key]) -> Void)?
}

/// Opt-in, read-only evidence of the exact values passed to actual transcript row constructors.
/// It provides no alternative activation path and is nil outside the serialized hosted proof.
@MainActor enum CompanionTranscriptActionProbe {
    enum Availability: Equatable {
        case approval(canRespond: Bool)
        case queued(canRemove: Bool, hasAction: Bool)
    }
    static var record: ((CompanionTarget, String, Availability) -> Void)?
}

/// Optional lifecycle evidence for hosted focus regressions. No draft/selection observation or focus mutation.
@MainActor enum CompanionComposerFocusProbe {
    enum Event: String {
        case appeared, disappeared, focusChanged, focusRequested, dismissalRequested, keyboardDismissed
    }
    static var record: ((Event, CompanionTarget, Bool) -> Void)?
}
#endif
