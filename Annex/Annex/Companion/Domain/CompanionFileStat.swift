import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// Conversation-owned metadata only. Pending, missing and unavailable paths never authorize chips.
struct CompanionFileStatCache: Sendable {
    static let batchLimit = 200
    static let capacity = 2_000
    private struct Lookup: Sendable { var id: UUID; var revision: UInt64 }
    private var positives: Set<String> = []
    private var misses: [String: UInt64] = [:]
    private var pending: [String: Lookup] = [:]
    private var attempts: [String: [TimeInterval]] = [:]
    private var lastAttemptRevision: [String: UInt64] = [:]
    private var owner = UUID()
    private(set) var revision: UInt64 = 0

    mutating func begin() -> UUID {
        if !pending.isEmpty { advanceRevision() }
        pending.removeAll(); owner = UUID(); return owner
    }
    mutating func cancel(generation token: UUID) {
        guard owner == token else { return }
        if !pending.isEmpty { advanceRevision() }
        pending.removeAll(); owner = UUID()
    }
    mutating func advanceRevision() { revision &+= 1 }
    var confirmedPaths: Set<String> { positives }
    func hasAnswer(_ path: String, revision requested: UInt64? = nil) -> Bool {
        positives.contains(path) || misses[path].map { $0 >= (requested ?? revision) } == true
    }
    func isConfirmed(_ path: String) -> Bool { positives.contains(path) }
    func authority(for paths: [String]) -> [String: UUID] {
        pending.filter { paths.contains($0.key) }.mapValues(\.id)
    }
    /// A revision is a demand, not an instruction to retry on a reply. The mounted
    /// request scheduler chooses the revision; this cache only admits bounded work.
    mutating func nextBatch(_ paths: [String], generation token: UUID, revision requested: UInt64? = nil,
                            now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [String] {
        guard token == owner else { return [] }
        let requested = requested ?? revision
        var batch: [String] = []
        for path in paths where !hasAnswer(path, revision: requested) && pending[path] == nil {
            if lastAttemptRevision[path].map({ $0 >= requested }) == true { continue }
            let recent = (attempts[path] ?? []).filter { now - $0 < 60 }
            guard recent.count < 3 else { continue }
            if attempts[path] == nil && attempts.count >= Self.capacity { continue }
            guard batch.count < Self.batchLimit else { break }
            attempts[path] = recent + [now]
            lastAttemptRevision[path] = requested
            pending[path] = .init(id: UUID(), revision: requested)
            batch.append(path)
        }
        return batch
    }
    /// A mounted demand blocked only by the rolling budget owns one wake;
    /// answered paths and paths already attempted in this revision need no timer.
    func nextAdmissionDeadline(_ paths: [String], revision requested: UInt64, now: TimeInterval) -> TimeInterval? {
        paths.compactMap { path -> TimeInterval? in
            guard !hasAnswer(path, revision: requested), pending[path] == nil,
                  lastAttemptRevision[path].map({ $0 < requested }) ?? true else { return nil }
            let recent = (attempts[path] ?? []).filter { now - $0 < 60 }
            guard recent.count >= 3 else { return nil }
            return recent.min().map { $0 + 60 }
        }.min()
    }
    mutating func complete(_ paths: [String], confirmed: Set<String>, generation token: UUID, authority: [String: UUID]? = nil) {
        guard token == owner else { return }
        for path in paths {
            guard let lookup = pending[path], authority == nil || authority?[path] == lookup.id else { continue }
            pending[path] = nil
            if confirmed.contains(path) { positives.insert(path); misses[path] = nil }
            else { misses[path] = lookup.revision }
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
    var queuedWorker: Task<Void, Never>?
    var workerID: UUID?
    var workerRevision: UInt64?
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
