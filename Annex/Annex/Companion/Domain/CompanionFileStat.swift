import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// Conversation-owned metadata only. Pending, missing and unavailable paths never authorize chips.
struct CompanionFileStatCache: Sendable {
    static let batchLimit = 200
    static let capacity = 2_000
    private var answers: [String: Bool] = [:]
    private var pending = Set<String>()
    private var generation = UUID()
    mutating func begin() -> UUID {
        pending.removeAll(); generation = UUID(); return generation
    }
    mutating func cancel(generation token: UUID) {
        guard generation == token else { return }
        pending.removeAll(); generation = UUID()
    }
    var confirmedPaths: Set<String> { Set(answers.compactMap { $0.value ? $0.key : nil }) }
    func hasAnswer(_ path: String) -> Bool { answers[path] != nil }
    func isConfirmed(_ path: String) -> Bool { answers[path] == true }
    /// A completed file-producing tool can make an earlier missing path exist. Preserve successes.
    /// Retire pending replies too: a pre-completion lookup must not reintroduce a stale negative.
    mutating func invalidateMissing(_ paths: Set<String>) -> UUID? {
        guard paths.contains(where: { answers[$0] == false || pending.contains($0) }) else { return nil }
        answers = answers.filter { $0.value || !paths.contains($0.key) }
        return begin()
    }
    mutating func nextBatch(_ paths: [String], generation token: UUID) -> [String] {
        guard token == generation else { return [] }
        var batch: [String] = []
        for path in paths where answers[path] == nil && !pending.contains(path) {
            guard answers.count + pending.count < Self.capacity, batch.count < Self.batchLimit else { break }
            pending.insert(path); batch.append(path)
        }
        return batch
    }
    mutating func complete(_ paths: [String], confirmed: Set<String>, generation token: UUID) {
        guard token == generation else { return }
        for path in paths where pending.remove(path) != nil { answers[path] = confirmed.contains(path) }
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
