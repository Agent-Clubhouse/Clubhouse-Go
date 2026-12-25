import Foundation

/// Value-only ownership fences. An old completion cannot remove or publish over its replacement.
struct CompanionHTMLThumbnailState {
    struct Result {
        enum Status { case rendered, overCap, failed, rejected }
        var status: Status
        var hash: String?
        var snapshot: Data?
    }
    struct Operation: Equatable {
        let key: String
        let generation: UUID
        let id = UUID()
    }
    struct KeyRevision: Hashable, Sendable {
        var reset: Int
        var key: Int
    }
    static func rawKey(_ key: String) -> String { CompanionRawPath(key).hexKey }
    private var scope: AnyHashable?
    private var generation = UUID()
    private var results = CompanionBoundedLRU<String, Result>(capacity: 24)
    private var pending: [String: Operation] = [:]
    private(set) var revision = 0
    private(set) var resetRevision = 0
    private(set) var keyRevisions: [String: Int] = [:]
    var ready: Set<String> { Set(results.keys) }
    func keyRevision(for key: String) -> KeyRevision {
        KeyRevision(reset: resetRevision, key: keyRevisions[Self.rawKey(key)] ?? 0)
    }
    func accepts(_ candidate: AnyHashable) -> Bool { scope == candidate }
    mutating func activate(_ next: AnyHashable?) {
        guard scope != next else { return }
        scope = next; reset()
    }
    mutating func reset() {
        generation = UUID(); results.removeAll(); pending.removeAll()
        keyRevisions.removeAll(); resetRevision += 1; revision += 1
    }
    mutating func cached(_ key: String) -> Result? { results.value(for: Self.rawKey(key)) }
    /// Non-mutating lookup of an already-rendered thumbnail snapshot so a promoted settled chip
    /// seeds its first frame synchronously without flashing back to a 48 pt icon (Refs #1313).
    func cachedSnapshot(for key: String) -> Data? {
        guard let result = results.peek(Self.rawKey(key)), result.status == .rendered else { return nil }
        return result.snapshot
    }
    mutating func begin(_ key: String) -> Operation? {
        let key = Self.rawKey(key)
        guard pending[key] == nil else { return nil }
        let operation = Operation(key: key, generation: generation)
        pending[key] = operation
        return operation
    }
    func owns(_ operation: Operation) -> Bool {
        operation.generation == generation && pending[operation.key] == operation
    }
    mutating func abandon(_ operation: Operation) {
        guard owns(operation) else { return }
        pending.removeValue(forKey: operation.key)
    }
    @discardableResult mutating func finish(_ operation: Operation, result: Result) -> Bool {
        guard owns(operation) else { return false }
        pending.removeValue(forKey: operation.key)
        results.set(result, for: operation.key)
        return true
    }
    mutating func invalidate(_ keys: [String]) {
        if keys.isEmpty {
            // Global invalidation: release every held lease and bump both resetRevision and revision.
            pending.removeAll()
            keyRevisions.removeAll()
            resetRevision += 1
            revision += 1
            return
        }
        let keySet = Set(keys.map(Self.rawKey))
        results.removeValues(forKeys: keySet)
        for key in keySet {
            // Release only invalidated keys' leases so unrelated settled HTML chips keep running
            // uninterrupted while live-tail chips observing global `revision` still reconcile safely.
            pending.removeValue(forKey: key)
            keyRevisions[key, default: 0] += 1
        }
        revision += 1
    }
}
