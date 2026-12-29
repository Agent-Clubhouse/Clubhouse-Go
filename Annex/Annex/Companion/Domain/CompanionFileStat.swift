import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// Exact UTF-8 byte key for file paths and reference IDs (#1229).
/// Prevents Swift canonical Unicode `String` equality/hashing from conflating byte-distinct
/// paths such as NFC `"caf\u{00E9}.html"` and NFD `"cafe\u{0301}.html"`.
nonisolated struct CompanionRawPath: Hashable, Sendable {
    private let key: CompanionExactIdentifier
    var string: String { key.rawValue }

    init(_ string: String) {
        // Share native storage, including long transcript text. Convert a bridged string
        // once so repeated hashing and comparisons need no UTF-16 traversal.
        let value = string.isContiguousUTF8 ? string : String(decoding: Array(string.utf8), as: UTF8.self)
        key = CompanionExactIdentifier(value)
    }

    /// Exact raw UTF-8 byte equality with an O(1) shared-buffer pointer fast path and `memcmp`
    /// fallback, avoiding unspecialized byte-by-byte `Sequence.elementsEqual` on long settled
    /// messages and tool outputs during Debug and streaming passes (#1229).
    nonisolated static func sameUTF8(_ lhs: String, _ rhs: String) -> Bool {
        let count = lhs.utf8.count
        guard count == rhs.utf8.count else { return false }
        if count == 0 { return true }
        if let fast = lhs.utf8.withContiguousStorageIfAvailable({ lb -> Bool? in
            rhs.utf8.withContiguousStorageIfAvailable { rb -> Bool in
                guard lb.count == rb.count else { return false }
                if lb.baseAddress == rb.baseAddress { return true }
                guard let lp = lb.baseAddress, let rp = rb.baseAddress else { return true }
                return memcmp(lp, rp, lb.count) == 0
            }
        }).flatMap({ $0 }) {
            return fast
        }
        return lhs.utf8.elementsEqual(rhs.utf8)
    }

    /// Collision-free ASCII encoding of the raw UTF-8 bytes for string-keyed caches.
    var hexKey: String {
        string.utf8.withContiguousStorageIfAvailable { $0.lowercaseHex } ?? string.utf8.lowercaseHex
    }
}

/// Text whose exact Unicode scalars matter, not only its canonical `==` (Refs #1287, #1229).
nonisolated protocol CompanionExactComparable: Equatable, Sendable {
    func hasSameScalars(as other: Self) -> Bool
}

extension String: CompanionExactComparable {
    nonisolated func hasSameScalars(as other: String) -> Bool { CompanionRawPath.sameUTF8(self, other) }
}

extension AttributedString: CompanionExactComparable {
    nonisolated func hasSameScalars(as other: AttributedString) -> Bool {
        unicodeScalars.elementsEqual(other.unicodeScalars)
    }
}

/// Holds displayed text so NFC and NFD spellings compare unequal, without copying it (Refs #1287).
nonisolated struct CompanionExactKey<Value: CompanionExactComparable>: Equatable, Sendable {
    let value: Value
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.value.hasSameScalars(as: rhs.value) }
}

/// Conversation-owned metadata only. Pending, missing and unavailable paths never authorize chips.
struct CompanionFileStatCache: Sendable {
    static let batchLimit = 200
    static let capacity = 2_000
    private struct Lookup: Sendable { var id: UUID; var revision: UInt64 }
    private var positives: Set<CompanionRawPath> = []
    private var misses: [CompanionRawPath: UInt64] = [:]
    private var pending: [CompanionRawPath: Lookup] = [:]
    private var attempts: [CompanionRawPath: [TimeInterval]] = [:]
    private var lastAttemptRevision: [CompanionRawPath: UInt64] = [:]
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
    var confirmedRawPaths: Set<CompanionRawPath> { positives }
    var confirmedPaths: Set<String> { Set(positives.map(\.string)) }
    func hasAnswer(_ path: String, revision requested: UInt64? = nil) -> Bool {
        hasAnswer(CompanionRawPath(path), revision: requested ?? revision)
    }
    private func hasAnswer(_ key: CompanionRawPath, revision requested: UInt64) -> Bool {
        positives.contains(key) || misses[key].map { $0 >= requested } == true
    }
    func isConfirmed(_ path: String) -> Bool { positives.contains(CompanionRawPath(path)) }
    func authority(for paths: [String]) -> [CompanionRawPath: UUID] {
        let keys = Set(paths.map(CompanionRawPath.init))
        return pending.filter { keys.contains($0.key) }.mapValues(\.id)
    }
    /// A revision is a demand, not an instruction to retry on a reply. The mounted
    /// request scheduler chooses the revision; this cache only admits bounded work.
    mutating func nextBatch(_ paths: [String], generation token: UUID, revision requested: UInt64? = nil,
                            now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [String] {
        guard token == owner else { return [] }
        let requested = requested ?? revision
        var batch: [String] = []
        // Never put two canonically-equal, byte-different paths in the same `Set<String>` reply batch.
        var batchCanonical: Set<String> = []
        for path in paths {
            let key = CompanionRawPath(path)
            guard !hasAnswer(key, revision: requested) && pending[key] == nil else { continue }
            guard batchCanonical.insert(path).inserted else { continue }
            if lastAttemptRevision[key].map({ $0 >= requested }) == true { continue }
            let recent = (attempts[key] ?? []).filter { now - $0 < 60 }
            guard recent.count < 3 else { continue }
            if attempts[key] == nil && attempts.count >= Self.capacity { continue }
            guard batch.count < Self.batchLimit else { break }
            attempts[key] = recent + [now]
            lastAttemptRevision[key] = requested
            pending[key] = .init(id: UUID(), revision: requested)
            batch.append(path)
        }
        return batch
    }
    /// A mounted demand blocked only by the rolling budget owns one wake;
    /// answered paths and paths already attempted in this revision need no timer.
    func nextAdmissionDeadline(_ paths: [String], revision requested: UInt64, now: TimeInterval) -> TimeInterval? {
        paths.compactMap { path -> TimeInterval? in
            let key = CompanionRawPath(path)
            guard !hasAnswer(key, revision: requested), pending[key] == nil,
                  lastAttemptRevision[key].map({ $0 < requested }) ?? true else { return nil }
            let recent = (attempts[key] ?? []).filter { now - $0 < 60 }
            guard recent.count >= 3 else { return nil }
            return recent.min().map { $0 + 60 }
        }.min()
    }
    mutating func complete(_ paths: [String], confirmed: Set<String>, generation token: UUID, authority: [CompanionRawPath: UUID]? = nil) {
        guard token == owner else { return }
        let confirmedRaw = Set(confirmed.map(CompanionRawPath.init))
        for path in paths {
            let key = CompanionRawPath(path)
            guard let lookup = pending[key], authority == nil || authority?[key] == lookup.id else { continue }
            pending[key] = nil
            if confirmedRaw.contains(key) { positives.insert(key); misses[key] = nil }
            else { misses[key] = lookup.revision }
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
        let requested = Set(paths.map(CompanionRawPath.init))
        return Set(rows.compactMap { row in
            guard let path = row["path"]?.string, requested.contains(CompanionRawPath(path)), row["exists"] == .bool(true) else { return nil }
            return path
        })
    }
}

/// Metadata authority is explicit even for archived conversations. No credentials or file bytes.
struct CompanionFileStatScope: Hashable, Sendable {
    var target: CompanionTarget
    var sessionID: String?
    var rules: CompanionFileLinkRules
    var epoch: String?
    var trust: UUID
    var context: CompanionFileStatContext
}
struct CompanionFileStatContext: Hashable, Sendable {
    var sessionID: String?
    var rules = CompanionFileLinkRules()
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
    func statConfirmed(confirmedPaths paths: Set<CompanionRawPath>, windows: Bool = false) -> Bool {
        switch self {
        case .image, .localImage: return true
        case .file, .link: return statPaths(windows: windows).contains { paths.contains(CompanionRawPath($0)) }
        }
    }
    func statConfirmed(confirmedPaths paths: Set<String>, windows: Bool = false) -> Bool {
        statConfirmed(confirmedPaths: Set(paths.map(CompanionRawPath.init)), windows: windows)
    }
}
