import Foundation

/// What the app tells a person about something that didn't go as asked, in one model (#1131). Every notice has one
/// place it belongs (its key), the words it shows, and, for a few, the detail its presentation needs. The store holds
/// them all in one `CompanionNotices`; views draw them with `CompanionNoticeLabel` or `companionNoticeAlert`.
struct CompanionNotice: Equatable, Sendable {
    enum Key: Hashable, Sendable {
        /// Why the last action on a chat failed: under the chat, its composer, its settings and its Dispatcher recovery.
        case operation(CompanionTarget)
        /// Why a helper or grant request's answer didn't go through, by the request's slot.
        case helperAnswer(slot: String)
        case grantAnswer(slot: String)
        /// Why a computer's last update request or update check failed.
        case appUpdate(hostID: String)
        case appUpdateCheck(hostID: String)
        /// Why turning a computer's Dispatcher on or off failed.
        case dispatcher(hostID: String)
        /// What the last Clear chat or Forget everything did, or why it didn't.
        case dispatcherReset(hostID: String)
        /// Why the new-agent sheet's quick agent or durable agent didn't start.
        case spawn
        case create
        /// Why the last pin or inactive change, or the last Dismiss or Clear all of finished runs, didn't reach the desktop.
        case projectState
        case finished
        /// Why an approval can't be allowed here yet, and why its full request couldn't be read.
        case fullReview(CompanionTarget, approvalID: String)
        case fullReviewFetch(CompanionTarget, approvalID: String)
        /// Shown once, as an alert: a helper request the desktop refused, a helper start's warning, and a request that
        /// left before its answer landed.
        case helperRequestRefused
        case helperStartWarning
        case grantRequestGone
        /// "Not sent —": a decision that didn't leave this device.
        case notSent(CompanionDecisionNotice.ID)

        /// How it reads: a failure, something to look at, or an outcome.
        var tone: Tone {
            switch self {
            case .projectState, .finished, .notSent: .warning
            case .dispatcherReset: .outcome
            default: .error
            }
        }
    }
    enum Tone: Sendable { case error, warning, outcome }
    enum Detail: Equatable, Sendable {
        case helperStart(CompanionHelperStartWarning)
        case notSent(CompanionDecisionNotice)
    }

    var text: String
    var detail: Detail?
    /// When it was last set: notices of one place keep the order they were recorded in.
    fileprivate(set) var order: UInt64 = 0

    init(_ text: String, detail: Detail? = nil) { self.text = text; self.detail = detail }
    init(_ warning: CompanionHelperStartWarning) {
        self.init("At approval: \(warning.message)\n\(warning.knownAtText)", detail: .helperStart(warning))
    }
    init(_ notice: CompanionDecisionNotice) { self.init(notice.message, detail: .notSent(notice)) }

    var helperStartWarning: CompanionHelperStartWarning? { if case .helperStart(let warning) = detail { warning } else { nil } }
    var decision: CompanionDecisionNotice? { if case .notSent(let notice) = detail { notice } else { nil } }
}

/// Every notice the store holds, one per key. Setting a key's text replaces what it showed.
struct CompanionNotices: Equatable, Sendable {
    private var storage: [CompanionNotice.Key: CompanionNotice] = [:]
    private var nextOrder: UInt64 = 0

    /// The words shown at `key`, or nil when nothing is.
    subscript(key: CompanionNotice.Key) -> String? {
        get { storage[key]?.text }
        set {
            if let newValue { set(CompanionNotice(newValue), for: key) } else { storage[key] = nil }
        }
    }
    func notice(_ key: CompanionNotice.Key) -> CompanionNotice? { storage[key] }
    mutating func set(_ notice: CompanionNotice, for key: CompanionNotice.Key) {
        var notice = notice
        nextOrder &+= 1
        notice.order = nextOrder
        storage[key] = notice
    }
    mutating func removeAll(where shouldRemove: (CompanionNotice.Key, CompanionNotice) -> Bool) {
        storage = storage.filter { !shouldRemove($0.key, $0.value) }
    }
    mutating func removeAll() { storage.removeAll() }
    var isEmpty: Bool { storage.isEmpty }
    /// Whether any notice's key matches.
    func contains(where matches: (CompanionNotice.Key) -> Bool) -> Bool { storage.keys.contains(where: matches) }
    /// The notices whose keys match, oldest first.
    func notices(where matches: (CompanionNotice.Key) -> Bool) -> [CompanionNotice] {
        storage.filter { matches($0.key) }.values.sorted { $0.order < $1.order }
    }
    /// The "Not sent" notices recorded for a computer, oldest first.
    func decisions(hostID: String) -> [CompanionDecisionNotice] {
        notices { if case .notSent(let id) = $0 { id.hostID == hostID } else { false } }.compactMap(\.decision)
    }
}
