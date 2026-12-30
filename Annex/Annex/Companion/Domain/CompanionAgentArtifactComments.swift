import Foundation
import ClubhouseTransport

/// Where a comment points in an artifact. Everything here was observed in an untrusted page: bounded data for the
/// desktop to match later, never instructions, and `selector` is never shown.
nonisolated struct CompanionArtifactAnchor: Codable, Equatable, Sendable {
    struct Rect: Codable, Equatable, Sendable {
        let x, y, width, height: Double
    }
    static let maximumText = 512
    private static let extent = 8192.0, maximumSide = 2048.0

    let selector: String
    let textQuote: String
    let rect: Rect

    /// Nil for anything out of bounds, so a hostile page can't make the phone hold or send an oversized anchor.
    init?(selector: String, textQuote: String, x: Double, y: Double, width: Double, height: Double) {
        guard !selector.isEmpty, selector.utf16.count <= Self.maximumText, textQuote.utf16.count <= Self.maximumText,
              [x, y, width, height].allSatisfy(\.isFinite) else { return nil }
        self.selector = selector
        self.textQuote = textQuote
        rect = Self.clamped(x: x, y: y, width: width, height: height)
    }

    /// The reply of `CompanionAgentArtifactPolicy.anchorObservation`.
    init?(observation: Any?) {
        guard let fields = observation as? [String: Any], fields.count == 6,
              let selector = fields["selector"] as? String, let quote = fields["textQuote"] as? String,
              let x = fields["x"] as? Double, let y = fields["y"] as? Double,
              let width = fields["width"] as? Double, let height = fields["height"] as? Double else { return nil }
        self.init(selector: selector, textQuote: quote, x: x, y: y, width: width, height: height)
    }

    /// The tapped spot itself, for when no element could be observed there.
    static func viewportPoint(x: Double, y: Double) -> Self {
        Self(point: clamped(x: x.isFinite ? x : 0, y: y.isFinite ? y : 0, width: 0, height: 0))
    }
    private init(point: Rect) {
        selector = ":root"
        textQuote = ""
        rect = point
    }

    private static func clamped(x: Double, y: Double, width: Double, height: Double) -> Rect {
        let x = min(max(x, 0), extent), y = min(max(y, 0), extent)
        return Rect(x: x, y: y, width: min(max(width, 0), maximumSide, extent - x),
                    height: min(max(height, 0), maximumSide, extent - y))
    }

    /// An anchor the desktop sent. One it couldn't have accepted itself keeps only its place.
    init(_ wire: AnnexAgentArtifact.Anchor) {
        self = Self(selector: wire.selector, textQuote: wire.textQuote, x: wire.rect.x, y: wire.rect.y,
                    width: wire.rect.width, height: wire.rect.height)
            ?? .viewportPoint(x: wire.rect.x, y: wire.rect.y)
    }
    var wire: AnnexAgentArtifact.Anchor {
        .init(selector: selector, textQuote: textQuote, rect: .init(x: rect.x, y: rect.y, width: rect.width, height: rect.height))
    }

    /// The quoted text on one short line, or nil when there is none. The only part of an anchor the UI shows.
    var excerpt: String? { excerpt(limit: 90) }

    func excerpt(limit: Int) -> String? {
        let visible = String(String.UnicodeScalarView(textQuote.unicodeScalars.map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator: " "
            default: scalar
            }
        }))
        let line = visible.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !line.isEmpty, line != selector.trimmingCharacters(in: .whitespacesAndNewlines), !Self.looksLikeSelector(line) else { return nil }
        return line.count > limit ? line.prefix(limit - 1).trimmingCharacters(in: .whitespaces) + "…" : line
    }

    /// The desktop's rule (`anchorDisplaySummary`): a quote that reads as a CSS selector is page markup, not page text.
    private static func looksLikeSelector(_ line: String) -> Bool {
        line.contains(":nth-child(") || line.contains(":nth-of-type(") || [
            #"^#[a-zA-Z_-][a-zA-Z0-9_\\-]*$"#,
            #"^\[[a-zA-Z_-][a-zA-Z0-9_-]*=(?:"[^"]*"|'[^']*'|[^\]]+)\]$"#,
            #"^[a-zA-Z][a-zA-Z0-9-]*(?:\s*>\s*[a-zA-Z][a-zA-Z0-9-]*)+$"#
        ].contains { line.range(of: $0, options: .regularExpression) != nil }
    }
}

/// An agent named in a comment. The desktop wakes it when `wakeIfSleeping` is set.
nonisolated struct CompanionArtifactMention: Codable, Equatable, Hashable, Sendable {
    let agentID, projectID, name: String
    let wakeIfSleeping: Bool
}

nonisolated struct CompanionArtifactCommentAuthor: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case user, agent, dispatcher }
    let kind: Kind
    var agentID: String? = nil
    let name: String
    static let user = Self(kind: .user, name: "You")
}

nonisolated struct CompanionArtifactReply: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let author: CompanionArtifactCommentAuthor
    let text: String
    let mentions: [CompanionArtifactMention]
    /// Milliseconds since 1970, like every artifact time.
    let createdAt: Int64
}

/// Who a desktop's agent ids belong to, for naming the authors and mentions in its threads.
nonisolated struct CompanionArtifactPeople: Sendable {
    var agents: [String: CompanionArtifactMention] = [:]
    var dispatcherIDs: Set<String> = []

    func mentions(_ ids: [String]?) -> [CompanionArtifactMention] {
        (ids ?? []).map { agents[$0] ?? CompanionArtifactMention(agentID: $0, projectID: "", name: $0, wakeIfSleeping: false) }
    }
}

nonisolated struct CompanionArtifactThread: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let artifactID: String
    let version: Int
    let anchor: CompanionArtifactAnchor
    let author: CompanionArtifactCommentAuthor
    let text: String
    let mentions: [CompanionArtifactMention]
    let assignedToDispatcher: Bool
    /// 0 for a comment saved before the desktop kept times.
    let createdAt: Int64
    var replies: [CompanionArtifactReply]

    var lastActivityAt: Int64 { replies.map(\.createdAt).max().map { max($0, createdAt) } ?? createdAt }

    /// Threads with the newest activity first; replies inside each one in the order they were written.
    static func sorted(_ threads: [Self]) -> [Self] {
        threads.map { thread in
            var thread = thread
            thread.replies.sort { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
            return thread
        }.sorted { lhs, rhs in
            lhs.lastActivityAt != rhs.lastActivityAt ? lhs.lastActivityAt > rhs.lastActivityAt : lhs.id < rhs.id
        }
    }

    static func merging(_ thread: Self, into threads: [Self]) -> [Self] {
        sorted(threads.filter { $0.id != thread.id } + [thread])
    }

    static func merging(_ reply: CompanionArtifactReply, threadID: String, into threads: [Self]) -> [Self] {
        sorted(threads.map { thread in
            guard thread.id == threadID else { return thread }
            var thread = thread
            thread.replies = thread.replies.filter { $0.id != reply.id } + [reply]
            return thread
        })
    }
}

nonisolated extension CompanionArtifactCommentAuthor {
    /// A person's comment. The desktop labels the ones without a name of their own "User" or "Mobile".
    static func person(_ name: String?) -> Self {
        let name = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return ["", "User", "Mobile"].contains(name) ? .user : Self(kind: .user, name: name)
    }
}

nonisolated extension CompanionArtifactReply {
    init(_ wire: AnnexAgentArtifact.CommentReply, people: CompanionArtifactPeople) {
        let author: CompanionArtifactCommentAuthor = switch wire.authorKind {
        case .user: .person(wire.authorName)
        case .agent: CompanionArtifactCommentAuthor(
            kind: wire.authorId.map(people.dispatcherIDs.contains) == true ? .dispatcher : .agent, agentID: wire.authorId, name: wire.authorName)
        }
        self.init(id: wire.id, author: author, text: wire.body, mentions: people.mentions(wire.mentions), createdAt: wire.createdAt)
    }
}

nonisolated extension CompanionArtifactThread {
    init(_ pin: AnnexAgentArtifact.Pin, artifactID: String, people: CompanionArtifactPeople) {
        self.init(id: pin.id, artifactID: artifactID, version: pin.version, anchor: CompanionArtifactAnchor(pin.anchor),
                  author: .person(pin.authorName), text: pin.comment, mentions: people.mentions(pin.mentions),
                  assignedToDispatcher: !people.dispatcherIDs.isDisjoint(with: pin.mentions ?? []),
                  createdAt: pin.createdAt ?? 0, replies: (pin.replies ?? []).map { CompanionArtifactReply($0, people: people) })
    }
}

/// What the user wrote, before it is tied to a place or a thread.
nonisolated struct CompanionArtifactCommentText: Codable, Equatable, Sendable {
    static let maximumBytes = 8192
    let text: String
    let mentions: [CompanionArtifactMention]
    var assignedToDispatcher = false

    static func isValid(_ text: String) -> Bool {
        text.utf8.count <= maximumBytes && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

nonisolated enum CompanionArtifactCommentRequest: Equatable, Sendable {
    case list(artifactID: String)
    /// `id` stays the same when the same comment is sent again, so a retry after a lost reply can't post it twice.
    case create(id: String, artifactID: String, version: Int, anchor: CompanionArtifactAnchor, body: CompanionArtifactCommentText)
    case reply(id: String, artifactID: String, threadID: String, body: CompanionArtifactCommentText)

    var artifactID: String {
        switch self {
        case .list(let id), .create(_, let id, _, _, _), .reply(_, let id, _, _): id
        }
    }
    func validate() throws {
        switch self {
        case .list: break
        case .create(_, _, _, _, let body), .reply(_, _, _, let body):
            guard CompanionArtifactCommentText.isValid(body.text) else { throw AnnexTransportError.commandTooLarge }
            // The desktop's own answer, without asking it.
            guard body.mentions.count <= AnnexAgentArtifact.commentCaps.mentions else {
                throw AnnexTransportError.rejected(status: 400, code: "agent-artifact:comment-budget")
            }
        }
    }

    /// The desktop request. Picked agents go by id, so it never has to guess between two with one name.
    var wire: AnnexAgentArtifact.Request {
        func draft(_ id: String, _ body: CompanionArtifactCommentText) -> AnnexAgentArtifact.CommentDraft {
            .init(comment: body.text, mentions: body.mentions.isEmpty ? nil : body.mentions.map(\.agentID),
                  assignToDispatcher: body.assignedToDispatcher ? true : nil, clientRequestId: id)
        }
        switch self {
        case .list(let artifactID): return .comments(id: artifactID)
        case .create(let id, let artifactID, let version, let anchor, let body):
            var draft = draft(id, body)
            draft.version = version
            draft.anchor = anchor.wire
            return .createComment(id: artifactID, draft: draft)
        case .reply(let id, let artifactID, let threadID, let body):
            return .reply(id: artifactID, threadID: threadID, draft: draft(id, body))
        }
    }
}

nonisolated enum CompanionArtifactCommentResult: Equatable, Sendable {
    case threads([CompanionArtifactThread])
    case posted(CompanionArtifactPost)

    /// Nil for a reply to anything but a comment request.
    init?(_ reply: AnnexAgentArtifact.Reply, people: CompanionArtifactPeople) {
        switch reply {
        case .comments(let list):
            self = .threads(list.comments.map { CompanionArtifactThread($0, artifactID: list.artifactId, people: people) })
        case .createdComment(let result):
            self = .posted(CompanionArtifactPost(
                entry: .thread(CompanionArtifactThread(result.comment, artifactID: result.artifactId, people: people)), deliveries: result.deliveries))
        case .createdReply(let result):
            self = .posted(CompanionArtifactPost(
                entry: .reply(CompanionArtifactReply(result.reply, people: people), threadID: result.threadId), deliveries: result.deliveries))
        case .list, .manifest, .asset, .notModified, .data, .mentionTargets: return nil
        }
    }
}

/// A comment or reply the desktop saved, and what became of telling each agent.
nonisolated struct CompanionArtifactPost: Equatable, Sendable {
    enum Entry: Equatable, Sendable {
        case thread(CompanionArtifactThread)
        case reply(CompanionArtifactReply, threadID: String)
    }
    let entry: Entry
    var deliveries: [AnnexAgentArtifact.DeliveryOutcome] = []

    var threadID: String {
        switch entry {
        case .thread(let thread): thread.id
        case .reply(_, let id): id
        }
    }
    func merged(into threads: [CompanionArtifactThread]) -> [CompanionArtifactThread] {
        switch entry {
        case .thread(let thread): CompanionArtifactThread.merging(thread, into: threads)
        case .reply(let reply, let id): CompanionArtifactThread.merging(reply, threadID: id, into: threads)
        }
    }

    /// One line per agent that didn't surely get the message. Nil when everyone did.
    var deliveryNotice: String? {
        let lines = deliveries.compactMap { delivery -> String? in
            let name = delivery.name
            return switch delivery.status {
            case .delivered, .wokenAndDelivered: nil
            case .unconfirmed: "\(name) may not have received this."
            case .waiting: "\(name) is waiting for an answer, so it wasn’t told."
            case .ambiguous: "More than one agent is named \(name), so none were told. Pick one from the @ list."
            case .refused where delivery.reason == "remote_target_refused": "\(name) is on another computer, so it wasn’t told."
            case .refused where delivery.reason == "dispatcher_disabled": "\(name) is turned off, so it wasn’t told."
            case .refused, .unavailable: "\(name) couldn’t be reached."
            }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}

nonisolated enum CompanionArtifactCommentFailure {
    /// The desktop answered that it saved nothing, so the same draft may be sent again with fresh mentions.
    static func isRefusal(_ error: any Error) -> Bool {
        switch error as? AnnexTransportError {
        case .rejected(let status, _, _): (400..<500).contains(status)
        case .forbidden: true
        default: false
        }
    }

    static func message(for error: any Error) -> String {
        let code: String? = switch error as? AnnexTransportError {
        case .rejected(_, let code, _), .rateLimited(let code, _): code
        case .forbidden: "agent-artifact:denied"
        default: nil
        }
        switch code {
        case "agent-artifact:denied": return "Not posted. This device may only be able to view, or the agent can’t be messaged from here."
        case "agent-artifact:ambiguous": return "Not posted. More than one agent has that name. Pick one from the @ list."
        case "agent-artifact:agent-waiting": return "Not posted. The agent is waiting for an answer. Answer it, then confirm again."
        case "agent-artifact:comment": return "Not posted. The computer couldn’t accept this text."
        case "agent-artifact:comment-budget": return "Not posted. There are too many mentions, or no room for more comments here."
        case "agent-artifact:anchor": return "Not posted. Tap another spot for this comment."
        case "agent-artifact:not-found": return "Not posted. This version or comment is no longer on the computer."
        case "agent-artifact:version-mismatch": return "Not posted. An earlier try may have gone through. Check the comments first."
        case "agent-artifact:rate": return "Not posted. The computer is busy. Try again in a moment."
        case "agent-artifact:unavailable": return "Not posted. The agent couldn’t be reached. Try again."
        default: break
        }
        if case .unsupportedCapability? = error as? AnnexTransportError { return "This computer isn’t accepting comments right now." }
        return "Couldn’t post. Check the connection to your computer, then confirm again."
    }
}

/// Adopted by services that can carry artifact comments. Each computer still has to offer them: without that,
/// there is no comment UI and nothing is asked of it.
@MainActor protocol CompanionArtifactCommentService: AnyObject {
    func agentArtifactCommentsSupported(for scope: CompanionAgentArtifactScope) -> Bool
    /// Every thread on the artifact for `.list`; what was posted otherwise.
    func agentArtifactComments(_ request: CompanionArtifactCommentRequest,
                               scope: CompanionAgentArtifactScope) async throws -> CompanionArtifactCommentResult
    /// The agents the desktop can tell, by its own account. Nil when only the phone's catalog knows them.
    func agentArtifactMentionDirectory(_ scope: CompanionAgentArtifactScope) async throws -> CompanionArtifactMentionDirectory?
}

@MainActor extension CompanionStore {
    private func commentService(for scope: CompanionAgentArtifactScope) -> (any CompanionArtifactCommentService)? {
        guard agentArtifactScope(for: scope.target) == scope,
              let service = serviceFeature((any CompanionArtifactCommentService).self),
              service.agentArtifactCommentsSupported(for: scope) else { return nil }
        return service
    }

    func agentArtifactCommentsSupported(for scope: CompanionAgentArtifactScope) -> Bool { commentService(for: scope) != nil }

    /// Refuses before anything is sent when the scope is stale or the computer doesn't offer comments.
    private func withCommentService<Value>(_ scope: CompanionAgentArtifactScope,
                                           _ body: @MainActor (any CompanionArtifactCommentService) async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        guard agentArtifactScope(for: scope.target) == scope else { throw AnnexTransportError.disconnected }
        guard let service = commentService(for: scope) else {
            throw AnnexTransportError.unsupportedCapability("agentArtifactComments")
        }
        let value = try await body(service)
        try Task.checkCancellation()
        guard agentArtifactScope(for: scope.target) == scope else { throw AnnexTransportError.disconnected }
        return value
    }

    func agentArtifactThreads(_ scope: CompanionAgentArtifactScope, artifactID: String) async throws -> [CompanionArtifactThread] {
        guard case .threads(let threads) = try await withCommentService(scope, { try await $0.agentArtifactComments(.list(artifactID: artifactID), scope: scope) }),
              threads.allSatisfy({ $0.artifactID == artifactID }) else { throw AnnexTransportError.malformedResponse }
        return CompanionArtifactThread.sorted(threads)
    }

    /// Creates a comment or adds a reply.
    func postAgentArtifactComment(_ request: CompanionArtifactCommentRequest,
                                  scope: CompanionAgentArtifactScope) async throws -> CompanionArtifactPost {
        if case .list = request { throw AnnexTransportError.invalidEndpoint }
        let result = try await withCommentService(scope) { service in
            try request.validate()
            return try await service.agentArtifactComments(request, scope: scope)
        }
        guard case .posted(let post) = result else { throw AnnexTransportError.malformedResponse }
        if case .thread(let thread) = post.entry, thread.artifactID != request.artifactID { throw AnnexTransportError.malformedResponse }
        return post
    }

    /// Nil when the computer can't say right now; the phone's catalog stands in.
    func agentArtifactMentionDirectory(_ scope: CompanionAgentArtifactScope) async -> CompanionArtifactMentionDirectory? {
        try? await withCommentService(scope) { try await $0.agentArtifactMentionDirectory(scope) }
    }

    /// The durable agents on the artifact's computer. Only that desktop can wake them.
    func agentArtifactMentionCandidates(for target: CompanionTarget) -> [CompanionArtifactMentionCandidate] {
        hosts.first { $0.id == target.hostID }.map {
            CompanionArtifactMentionCandidate.candidates(in: $0, currentProjectID: target.projectID)
        } ?? []
    }

    /// The user's name for the Dispatcher, or "Dispatcher" when it is off, unnamed or blank.
    func agentArtifactDispatcherName(for target: CompanionTarget) -> String {
        CompanionArtifactMentionDirectory.dispatcherName(hosts.first { $0.id == target.hostID }?.dispatcherDisplayName)
    }
}

/// Who can be told about a comment, and what the user calls their Dispatcher.
struct CompanionArtifactMentionDirectory: Equatable, Sendable {
    let dispatcherName: String
    /// Nil while the Dispatcher is off: the desktop would refuse the assignment.
    let assignLabel: String?
    let candidates: [CompanionArtifactMentionCandidate]

    init(dispatcherName: String, assignLabel: String?, candidates: [CompanionArtifactMentionCandidate]) {
        self.dispatcherName = dispatcherName
        self.assignLabel = assignLabel
        self.candidates = candidates
    }

    init(_ wire: AnnexAgentArtifact.MentionTargets, scope: CompanionTarget) {
        dispatcherName = Self.dispatcherName(wire.dispatcherName)
        let label = wire.assignToDispatcherLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        assignLabel = !wire.targets.contains { $0.kind == .dispatcher } ? nil
            : label.isEmpty ? Self.assignLabel(wire.dispatcherName) : label
        candidates = CompanionArtifactMentionCandidate.sorted(wire.targets.compactMap { CompanionArtifactMentionCandidate($0, scope: scope) })
    }

    nonisolated static func dispatcherName(_ name: String?) -> String {
        CompanionDispatcher.chatDisplayName(name).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    nonisolated static func assignLabel(_ name: String?) -> String { "Assign to \(dispatcherName(name))" }
}

struct CompanionArtifactMentionCandidate: Identifiable, Equatable, Sendable {
    let id: CompanionTarget
    let name: String
    let projectName: String
    let isSleeping: Bool
    let isCurrentProject: Bool

    var mention: CompanionArtifactMention {
        .init(agentID: id.agentID, projectID: id.projectID, name: name, wakeIfSleeping: isSleeping)
    }

    /// Nil for a name that can't be written as `@Name` on one line.
    private static func usable(_ name: String) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name.contains(where: \.isNewline) ? nil : name
    }

    static func candidates(in host: CompanionHost, currentProjectID: String) -> [Self] {
        sorted(host.projects.flatMap { project in
            project.agents.compactMap { agent -> Self? in
                guard !agent.isQuick, !agent.isDispatcher, let name = usable(agent.name) else { return nil }
                return Self(id: agent.id, name: name, projectName: project.name,
                            isSleeping: agent.isSleepingOnDesktop ?? (agent.status == .sleeping),
                            isCurrentProject: project.id == currentProjectID)
            }
        })
    }

    static func sorted(_ candidates: [Self]) -> [Self] {
        candidates.sorted { lhs, rhs in
            if lhs.isCurrentProject != rhs.isCurrentProject { return lhs.isCurrentProject }
            let order = lhs.name.compare(rhs.name, options: [.caseInsensitive, .diacriticInsensitive, .numeric])
            if order != .orderedSame { return order == .orderedAscending }
            return (lhs.id.projectID, lhs.id.agentID) < (rhs.id.projectID, rhs.id.agentID)
        }
    }
}

extension CompanionArtifactMentionCandidate {
    init?(_ target: AnnexAgentArtifact.MentionTarget, scope: CompanionTarget) {
        guard let name = Self.usable(target.name) else { return nil }
        let isDispatcher = target.kind == .dispatcher
        let projectID = target.projectId ?? (isDispatcher ? CompanionDispatcher.defaultProjectID : "")
        self.init(id: CompanionTarget(hostID: scope.hostID, projectID: projectID, agentID: target.agentId), name: name,
                  projectName: target.projectName ?? (isDispatcher && name != CompanionDispatcher.name ? CompanionDispatcher.name : ""),
                  isSleeping: !target.running, isCurrentProject: projectID == scope.projectID)
    }
}

/// One Confirm. Trying the same draft again sends the same id, so the desktop can tell a retry from a second comment.
struct CompanionArtifactCommentAttempt {
    struct Draft: Equatable {
        let text: String
        let picked: [CompanionTarget]
        let assigned: Bool
        /// Where a new comment points. Moving it makes another draft. Nil for replies.
        var place: Place?
        struct Place: Equatable {
            let version: Int
            let anchor: CompanionArtifactAnchor
        }
    }
    let id: String
    let draft: Draft
    let body: CompanionArtifactCommentText
    /// The desktop said it saved nothing, so its request id is free for a corrected body.
    private(set) var wasRefused = false

    /// What a retry should build on. Nil when the desktop already used this id for another body.
    func failed(with error: any Error) -> Self? {
        if case .rejected(_, "agent-artifact:version-mismatch"?, _)? = error as? AnnexTransportError { return nil }
        var attempt = self
        attempt.wasRefused = CompanionArtifactCommentFailure.isRefusal(error)
        return attempt
    }

    /// Agents waking, renamed or listed since the last try must not change what an uncertain retry sends: a different
    /// body under the same id is refused, and a new id could post twice.
    static func next(for draft: Draft, after previous: Self?, candidates: [CompanionArtifactMentionCandidate]) -> Self {
        let previous = previous?.draft == draft ? previous : nil
        if let previous, !previous.wasRefused { return previous }
        return Self(id: previous?.id ?? UUID().uuidString.lowercased(), draft: draft,
                    body: CompanionArtifactCommentText(
                        text: draft.text.trimmingCharacters(in: .whitespacesAndNewlines),
                        mentions: CompanionArtifactMentionParser.resolve(draft.text, picked: draft.picked, candidates: candidates),
                        assignedToDispatcher: draft.assigned))
    }
}

/// Finds, completes and resolves `@Name` in plain comment text.
enum CompanionArtifactMentionParser {
    struct Query: Equatable {
        /// From the `@` up to the caret.
        let range: Range<String.Index>
        let text: String
    }
    private static let maximumQuery = 64
    private static let folding: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    /// An `@` opens a mention only at the start or after whitespace, never inside an address like `a@b.com`.
    private static func opensMention(_ at: String.Index, in text: String) -> Bool {
        text[at] == "@" && (at == text.startIndex || text[text.index(before: at)].isWhitespace)
    }

    /// The mention being typed at the caret, or at the end of the text without one.
    static func query(in text: String, caret: String.Index? = nil) -> Query? {
        let caret = caret ?? text.endIndex
        guard caret <= text.endIndex else { return nil }
        var index = caret
        for _ in 0...maximumQuery {
            guard index > text.startIndex else { return nil }
            index = text.index(before: index)
            if text[index].isNewline { return nil }
            if text[index] == "@" {
                guard opensMention(index, in: text) else { return nil }
                return Query(range: index..<caret, text: String(text[text.index(after: index)..<caret]))
            }
        }
        return nil
    }

    /// Current project first, then names starting with the query, then names with a later word starting with it.
    static func matches(_ query: String, in candidates: [CompanionArtifactMentionCandidate]) -> [CompanionArtifactMentionCandidate] {
        guard !query.isEmpty else { return candidates }
        guard query.first?.isWhitespace == false else { return [] }
        // "@Cedar " is finished, even if another agent is called "Cedar Two".
        guard !candidates.contains(where: { candidate in
            nameEnd(candidate.name, in: query, at: query.startIndex).map { $0 < query.endIndex } ?? false
        }) else { return [] }
        func rank(_ name: String) -> Int? {
            if name.range(of: query, options: folding.union(.anchored)) != nil { return 0 }
            let laterWord = name.indices.contains { index in
                index > name.startIndex && !name[index].isWhitespace && name[name.index(before: index)].isWhitespace
                    && name.range(of: query, options: folding.union(.anchored), range: index..<name.endIndex) != nil
            }
            return laterWord ? 1 : nil
        }
        return candidates.enumerated().compactMap { offset, candidate in
            rank(candidate.name).map { (candidate.isCurrentProject ? 0 : 1, $0, offset, candidate) }
        }.sorted { ($0.0, $0.1, $0.2) < ($1.0, $1.1, $1.2) }.map(\.3)
    }

    /// Replaces what was typed with `@Name ` and returns where the caret goes.
    static func insert(_ name: String, for query: Query, in text: String) -> (text: String, caret: String.Index) {
        var end = query.range.upperBound
        while end < text.endIndex, !text[end].isWhitespace { end = text.index(after: end) }
        let before = text[..<query.range.lowerBound] + "@" + name + " "
        // Reuse a space that is already there.
        if end < text.endIndex, text[end] == " " { end = text.index(after: end) }
        let result = String(before) + text[end...]
        return (result, String.Index(utf16Offset: before.utf16.count, in: result))
    }

    /// For each `@Name` in the text, every agent it could mean.
    private static func occurrences(in text: String, candidates: [CompanionArtifactMentionCandidate]) -> [[CompanionArtifactMentionCandidate]] {
        text.indices.compactMap { at in
            guard opensMention(at, in: text) else { return nil }
            let start = text.index(after: at)
            let named = candidates.compactMap { candidate in nameEnd(candidate.name, in: text, at: start).map { (candidate, $0) } }
            // "@Cedar Two" is Cedar Two, not Cedar.
            guard let longest = named.map(\.1).max() else { return nil }
            return named.filter { $0.1 == longest }.map(\.0)
        }
    }

    /// Forgets picks whose `@Name` is no longer in the text, oldest first, so a deleted mention can't decide what the same
    /// name means later. Call on every edit. A pick missing from `candidates` stays: its computer may be reconnecting.
    static func prune(_ picked: [CompanionTarget], for text: String,
                      candidates: [CompanionArtifactMentionCandidate]) -> [CompanionTarget] {
        guard !picked.isEmpty else { return picked }
        var open = occurrences(in: text, candidates: candidates).map { Set($0.map(\.id)) }
        let known = Set(candidates.map(\.id))
        return picked.reversed().filter { id in
            guard known.contains(id) else { return true }
            guard let index = open.firstIndex(where: { $0.contains(id) }) else { return false }
            open.remove(at: index)
            return true
        }.reversed()
    }

    /// The agents named in the finished text. Names picked from the list win when several agents share one; a name typed
    /// by hand counts only when it can mean a single agent.
    static func resolve(_ text: String, picked: [CompanionTarget],
                        candidates: [CompanionArtifactMentionCandidate]) -> [CompanionArtifactMention] {
        var unused = picked
        var found: [CompanionArtifactMentionCandidate] = []
        for same in occurrences(in: text, candidates: candidates) {
            let local = same.filter(\.isCurrentProject)
            let choice: CompanionArtifactMentionCandidate?
            if let index = unused.firstIndex(where: { id in same.contains { $0.id == id } }) {
                let id = unused.remove(at: index)
                choice = same.first { $0.id == id }
            } else if let again = found.last(where: { used in same.contains { $0.id == used.id } }) {
                choice = again
            } else {
                choice = same.count == 1 ? same[0] : local.count == 1 ? local[0] : nil
            }
            if let choice, !found.contains(where: { $0.id == choice.id }) { found.append(choice) }
        }
        return found.map(\.mention)
    }

    /// Where `name` ends if the text at `start` spells it and then stops, so "@River" isn't found in "@Riverside".
    private static func nameEnd(_ name: String, in text: String, at start: String.Index) -> String.Index? {
        guard let range = text.range(of: name, options: folding.union(.anchored), range: start..<text.endIndex) else { return nil }
        guard range.upperBound < text.endIndex else { return range.upperBound }
        func continuesName(_ character: Character) -> Bool { character.isLetter || character.isNumber || character == "_" }
        let next = text[range.upperBound]
        if next == "." || next == "-" {
            // Like the desktop: "@Navi.com" and "@Navi-bot" are other names, "@Navi." ends a sentence.
            let after = text.index(after: range.upperBound)
            return after < text.endIndex && continuesName(text[after]) ? nil : range.upperBound
        }
        return continuesName(next) || next == "@" ? nil : range.upperBound
    }
}
