import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// Conversation-owned metadata only. Pending, missing and unavailable paths never authorize chips.
struct CompanionFileStatCache: Sendable {
    static let batchLimit = 200
    static let capacity = 2_000
    private var answers: [String: Bool] = [:]
    private var pending: [String: UUID] = [:]
    private var retiredPending: Set<String> = []
    private var provisionalMissing: Set<String> = []
    private var generation = UUID()
    mutating func begin() -> UUID {
        pending.removeAll(); retiredPending.removeAll(); generation = UUID(); return generation
    }
    mutating func cancel(generation token: UUID) {
        guard generation == token else { return }
        pending.removeAll(); retiredPending.removeAll(); generation = UUID()
    }
    var confirmedPaths: Set<String> { Set(answers.compactMap { $0.value ? $0.key : nil }) }
    func hasAnswer(_ path: String) -> Bool { answers[path] != nil }
    func isConfirmed(_ path: String) -> Bool { answers[path] == true }
    /// Retire only these paths' answers/lookup tokens; unrelated in-flight results stay authoritative.
    @discardableResult mutating func invalidateMissing(_ paths: Set<String>) -> Bool {
        var changed = false
        for path in paths {
            provisionalMissing.remove(path)
            retiredPending.remove(path)
            if answers[path] == false { answers[path] = nil; changed = true }
            if pending.removeValue(forKey: path) != nil { changed = true }
        }
        return changed
    }
    /// Keep a pending write's missing answer render-stable, but never durable
    /// across an authoritative history refresh that may replace its lost completion.
    mutating func invalidateProvisionalMissing() {
        invalidateMissing(provisionalMissing)
    }
    /// An authoritative transcript supersedes every outstanding observation,
    /// regardless of when a tool appeared. Keep durable answers and row leases.
    mutating func retirePendingForHistoryReplacement() {
        // Keep the request coalesced until its reply: repeated replacements
        // cannot enqueue parallel work. Only a retired missing answer needs a retry.
        retiredPending.formUnion(pending.keys)
    }
    func authority(for paths: [String]) -> [String: UUID] {
        pending.filter { paths.contains($0.key) }
    }
    mutating func nextBatch(_ paths: [String], generation token: UUID) -> [String] {
        guard token == generation else { return [] }
        var batch: [String] = []
        for path in paths where answers[path] == nil && pending[path] == nil {
            guard answers.count + pending.count < Self.capacity, batch.count < Self.batchLimit else { break }
            pending[path] = UUID()
            batch.append(path)
        }
        return batch
    }
    mutating func complete(_ paths: [String], confirmed: Set<String>, generation token: UUID, authority: [String: UUID]? = nil, provisional pathsBeingWritten: Set<String> = []) {
        guard token == generation else { return }
        for path in paths {
            guard let pendingToken = pending[path], authority == nil || authority?[path] == pendingToken else { continue }
            let retired = retiredPending.remove(path) != nil
            pending[path] = nil
            if retired && !confirmed.contains(path) { continue }
            answers[path] = confirmed.contains(path)
            if !confirmed.contains(path), pathsBeingWritten.contains(path) { provisionalMissing.insert(path) }
            else { provisionalMissing.remove(path) }
        }
    }
}

extension CompanionContentReference {
    func statPaths(windows: Bool = false) -> [String] {
        switch self {
        case .file(let path): return [Self.pathWithoutLocation(path)]
        case .link(let href): return Self.linkPaths(href, windows: windows)
        case .image, .localImage: return []
        }
    }
    func statConfirmed(in cache: CompanionFileStatCache, windows: Bool = false) -> Bool {
        switch self {
        case .image, .localImage: return true
        case .file, .link: return statPaths(windows: windows).contains { cache.isConfirmed($0) }
        }
    }
}

/// Only requested metadata can authorize a chip; a malformed response authorizes nothing.
enum CompanionFileStatResponse {
    static func confirmed(_ value: AnnexJSON, requested paths: [String]) throws -> Set<String> {
        guard value["version"]?.integer == 1, case .array(let rows)? = value["paths"], rows.count <= 200 else {
            throw AnnexTransportError.malformedResponse
        }
        let requested = Set(paths)
        return Set(rows.compactMap { row in
            guard let path = row["path"]?.string, requested.contains(path), row["exists"] == .bool(true) else { return nil }
            return path
        })
    }
}

/// Metadata authority is explicit even for archived conversations. No credentials or file bytes.
struct CompanionFileStatScope: Hashable, Sendable {
    var target: CompanionTarget
    var sessionID: String?
    var roots: CompanionContentRoots
    var epoch: String?
    var trust: UUID
    var context: CompanionFileStatContext
}
struct CompanionFileStatContext: Hashable, Sendable {
    var sessionID: String?
    var roots = CompanionContentRoots()
    var loaded = false
}
struct CompanionFileStatWork: Sendable {
    var cache = CompanionFileStatCache()
    var generation: UUID
    var requests: [UUID: [String]] = [:]
    var worker: Task<Void, Never>?
    var lastUsed: UInt64 = 0
    init() { generation = cache.begin() }
}
extension CompanionContentReference {
    func statConfirmed(confirmedPaths paths: Set<String>, windows: Bool = false) -> Bool {
        switch self {
        case .image, .localImage: return true
        case .file, .link: return statPaths(windows: windows).contains { paths.contains($0) }
        }
    }
}
