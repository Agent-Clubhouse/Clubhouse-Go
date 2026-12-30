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

    /// The quoted text on one short line, or nil when there is none. The only part of an anchor the UI shows.
    var excerpt: String? {
        let visible = String(String.UnicodeScalarView(textQuote.unicodeScalars.map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator: " "
            default: scalar
            }
        }))
        let line = visible.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !line.isEmpty else { return nil }
        return line.count > 90 ? line.prefix(89).trimmingCharacters(in: .whitespaces) + "…" : line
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

nonisolated struct CompanionArtifactThread: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let artifactID: String
    let version: Int
    let anchor: CompanionArtifactAnchor
    let author: CompanionArtifactCommentAuthor
    let text: String
    let mentions: [CompanionArtifactMention]
    let assignedToDispatcher: Bool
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
        }
    }
}

/// Adopted only by services that can carry artifact comments. The live service doesn't adopt it: no released desktop
/// has comment routes for the phone, so nothing can be asked of one until its contract is added here.
@MainActor protocol CompanionArtifactCommentService: AnyObject {
    func agentArtifactCommentsSupported(for target: CompanionTarget) -> Bool
    /// Every thread on the artifact for `.list`; the one created or replied to otherwise.
    func agentArtifactComments(_ request: CompanionArtifactCommentRequest,
                               scope: CompanionAgentArtifactScope) async throws -> [CompanionArtifactThread]
    /// The id of each artifact whose threads changed.
    func agentArtifactCommentChanges(_ scope: CompanionAgentArtifactScope) -> AsyncStream<String>
}

@MainActor extension CompanionStore {
    private func commentService(for target: CompanionTarget) -> (any CompanionArtifactCommentService)? {
        guard agentArtifactScope(for: target) != nil,
              let service = serviceFeature((any CompanionArtifactCommentService).self),
              service.agentArtifactCommentsSupported(for: target) else { return nil }
        return service
    }

    func agentArtifactCommentsSupported(for target: CompanionTarget) -> Bool { commentService(for: target) != nil }

    private func perform(_ request: CompanionArtifactCommentRequest, scope: CompanionAgentArtifactScope) async throws -> [CompanionArtifactThread] {
        try Task.checkCancellation()
        guard let service = commentService(for: scope.target) else {
            throw AnnexTransportError.unsupportedCapability("agentArtifactComments")
        }
        guard agentArtifactScope(for: scope.target) == scope else { throw AnnexTransportError.disconnected }
        try request.validate()
        let threads = try await service.agentArtifactComments(request, scope: scope)
        try Task.checkCancellation()
        guard agentArtifactScope(for: scope.target) == scope else { throw AnnexTransportError.disconnected }
        guard threads.allSatisfy({ $0.artifactID == request.artifactID }) else { throw AnnexTransportError.malformedResponse }
        return threads
    }

    func agentArtifactThreads(_ scope: CompanionAgentArtifactScope, artifactID: String) async throws -> [CompanionArtifactThread] {
        CompanionArtifactThread.sorted(try await perform(.list(artifactID: artifactID), scope: scope))
    }

    /// Creates a comment or adds a reply, and returns its whole thread.
    func postAgentArtifactComment(_ request: CompanionArtifactCommentRequest,
                                  scope: CompanionAgentArtifactScope) async throws -> CompanionArtifactThread {
        if case .list = request { throw AnnexTransportError.invalidEndpoint }
        let threads = try await perform(request, scope: scope)
        guard threads.count == 1, let thread = CompanionArtifactThread.sorted(threads).first else {
            throw AnnexTransportError.malformedResponse
        }
        return thread
    }

    func agentArtifactCommentChanges(_ scope: CompanionAgentArtifactScope) -> AsyncStream<String> {
        guard agentArtifactScope(for: scope.target) == scope, let service = commentService(for: scope.target) else {
            return AsyncStream { $0.finish() }
        }
        return service.agentArtifactCommentChanges(scope)
    }

    /// The durable agents on the artifact's computer. Only that desktop can wake them.
    func agentArtifactMentionCandidates(for target: CompanionTarget) -> [CompanionArtifactMentionCandidate] {
        hosts.first { $0.id == target.hostID }.map {
            CompanionArtifactMentionCandidate.candidates(in: $0, currentProjectID: target.projectID)
        } ?? []
    }

    /// The user's name for the Dispatcher, or "Dispatcher" when it is off, unnamed or blank.
    func agentArtifactDispatcherName(for target: CompanionTarget) -> String {
        CompanionDispatcher.chatDisplayName(hosts.first { $0.id == target.hostID }?.dispatcherDisplayName)
    }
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

    static func candidates(in host: CompanionHost, currentProjectID: String) -> [Self] {
        host.projects.flatMap { project in
            project.agents.compactMap { agent -> Self? in
                let name = agent.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !agent.isQuick, !agent.isDispatcher, !name.isEmpty, !name.contains(where: \.isNewline) else { return nil }
                return Self(id: agent.id, name: name, projectName: project.name,
                            isSleeping: agent.isSleepingOnDesktop ?? (agent.status == .sleeping),
                            isCurrentProject: project.id == currentProjectID)
            }
        }.sorted { lhs, rhs in
            if lhs.isCurrentProject != rhs.isCurrentProject { return lhs.isCurrentProject }
            let order = lhs.name.compare(rhs.name, options: [.caseInsensitive, .diacriticInsensitive, .numeric])
            if order != .orderedSame { return order == .orderedAscending }
            return (lhs.id.projectID, lhs.id.agentID) < (rhs.id.projectID, rhs.id.agentID)
        }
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
        let next = text[range.upperBound]
        return next.isLetter || next.isNumber || next == "_" || next == "-" || next == "@" ? nil : range.upperBound
    }
}
