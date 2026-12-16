#if DEBUG
/// A non-observable, opt-in hook for hosted rendering regressions. It never records transcript content.
@MainActor enum CompanionConversationBuildProbe {
    enum Kind: Equatable { case body, timeline }
    static var record: ((Kind, CompanionTarget) -> Void)?
    enum ChromeKind: Equatable { case composer, header, grantFooter, pendingDecisions }
    static var recordChrome: ((ChromeKind, CompanionTarget) -> Void)?
    enum KeyboardConsumer { case menus, header }
    static var recordKeyboardConsumer: ((KeyboardConsumer, CompanionTarget, Bool) -> Void)?
    static var recordFooterAvailableHeight: ((CompanionTarget, Double) -> Void)?
    static var tracePendingDecisions = false
    static var recordMessage: ((String) -> Void)?
    /// Fires when the settled-prefix transcript section evaluates its body (#1229).
    static var recordSettledSection: ((CompanionTarget, Int) -> Void)?
    /// A row's content links body: they follow the conversation's content presenter (#1127).
    static var recordContentLinks: (() -> Void)?
    /// The conversation content previews modifier body (Refs #1239).
    static var recordContentPreviews: ((CompanionTarget) -> Void)?
    /// A full-event review button body (Refs #1239).
    static var recordFullEventButton: (() -> Void)?
    /// An approval card body (Refs #1239).
    static var recordApprovalCard: ((String) -> Void)?
    /// `CompanionRootView.body` evaluation count (Refs #1261).
    static var recordRoot: (() -> Void)?
    /// A voice call card's body, with the text it shows (#1033).
    static var recordVoiceCall: ((CompanionVoiceCallCard) -> Void)?
    /// A worker render receipt published to the transcript (#959): snapshot keys only, never source text.
    static var recordRenderReceipt: ((CompanionTarget, [String: CompanionDeferredMarkdown.Input.Key]) -> Void)?
    /// An explicit `scrollTo("latest")` issued by the transcript lifecycle observer (Refs #1252).
    static var recordScrollToLatest: ((CompanionTarget) -> Void)?
    /// The top-bar `otherAgentBanner` rendered for a waiting agent (Refs #1261).
    static var recordOtherAgentBanner: ((CompanionTarget) -> Void)?
    /// `@State` write in `CompanionConversationView.recordHeaderSide` (header insets/width/span, Refs #1261).
    static var recordHeaderSideStateWrite: ((CompanionTarget) -> Void)?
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
