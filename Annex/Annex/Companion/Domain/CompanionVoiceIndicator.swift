import Foundation

// Voice indicator inputs, accessibility and call-state mapping, shared by the Cosmic stage (CompanionCosmicV2*,
// CompanionCosmicV3Orbit). Platform-free and visual only: it reads call state and never changes it, never answers
// approvals, and sends nothing anywhere.

// MARK: Inputs (the desktop's names)

nonisolated enum CompanionVoiceIndicatorState: String, CaseIterable, Sendable { case idle, think, listen, speak }

nonisolated struct CompanionVoiceIndicatorPicture: Equatable, Sendable {
    /// Stable key for the local cached image (never uploaded).
    let cacheKey: String
}

nonisolated struct CompanionVoiceIndicatorInput: Equatable, Sendable {
    var state: CompanionVoiceIndicatorState
    var muted: Bool
    var level: Double
    var inputLevel: Double? = nil
    var outputLevel: Double? = nil
    var approvalPending: Bool = false
    var reducedMotion: Bool
    var highContrast: Bool = false
    var picture: CompanionVoiceIndicatorPicture? = nil
    var initials: String? = nil
    var fallbackColor: String
}

nonisolated struct CompanionVoiceIndicatorWeights: Equatable, Sendable {
    var idle = 0.0, listen = 1.0, think = 0.0, speak = 0.0
    subscript(_ s: CompanionVoiceIndicatorState) -> Double {
        get { switch s { case .idle: idle; case .listen: listen; case .think: think; case .speak: speak } }
        set { switch s { case .idle: idle = newValue; case .listen: listen = newValue; case .think: think = newValue; case .speak: speak = newValue } }
    }
}

// MARK: PRNG

/// mulberry32, bit-exact with the reference (uint32 arithmetic).
nonisolated struct CompanionMulberry32: Sendable {
    private var a: UInt32
    init(seed: UInt32) { a = seed }
    mutating func next() -> Double {
        a = a &+ 0x6d2b79f5
        var t = a
        t = (t ^ (t >> 15)) &* (t | 1)
        t ^= t &+ ((t ^ (t >> 7)) &* (t | 61))
        return Double(t ^ (t >> 14)) / 4_294_967_296
    }
}

// MARK: Accessibility

/// Announces only meaningful changes: state, mute and attention. Never per frame or per level.
nonisolated struct CompanionVoiceIndicatorAnnouncer: Equatable, Sendable {
    private var last: Snapshot?
    struct Snapshot: Equatable, Sendable { let state: CompanionVoiceIndicatorState; let muted: Bool; let attention: Bool }

    static func label(_ s: Snapshot, name: String) -> String {
        var parts: [String]
        switch s.state {
        case .idle: parts = ["\(name) is idle"]
        case .think: parts = ["\(name) is thinking"]
        case .listen: parts = [s.muted ? "\(name) is listening, you're muted" : "\(name) is listening"]
        case .speak: parts = ["\(name) is speaking"]
        }
        if s.muted, s.state != .listen { parts.append("you're muted") }
        if s.attention { parts.append("approval needed") }
        return parts.joined(separator: ", ")
    }

    /// The announcement for this update, or nil when nothing meaningful changed. Level isn't an input, and turn
    /// taking (listen ⇄ speak) only updates the label: announcing every turn would talk over the Dispatcher.
    mutating func update(state: CompanionVoiceIndicatorState, muted: Bool, attention: Bool, name: String) -> String? {
        let now = Snapshot(state: state, muted: muted, attention: attention)
        defer { last = now }
        guard let last, Self.announced(last) != Self.announced(now) else { return nil }
        return Self.label(now, name: name)
    }

    private static func announced(_ s: Snapshot) -> Snapshot {
        Snapshot(state: s.state == .speak ? .listen : s.state, muted: s.muted, attention: s.attention)
    }
}

// MARK: Call state → indicator (phone adapter)

/// Maps the voice call to the indicator's inputs. Read-only: it never changes call state.
/// Honest limits: the phone exposes the REMOTE audio level only; there's no local mic level yet, so `listen`
/// shows its alive carrier rather than your voice. Speech is inferred from that level or a non-final voice line.
nonisolated struct CompanionVoiceIndicatorAdapter: Equatable, Sendable {
    static let speakingThreshold = 0.06
    /// How long `speak` holds after the level drops, so word gaps don't flicker the state.
    static let speakingRelease = 0.6

    private(set) var speaking = false
    private var quietSince: Double?

    mutating func state(phase: CompanionVoicePhase, isStandby: Bool, isInterrupted: Bool, remoteLevel: Double,
                        voiceLineInProgress: Bool, now: Double) -> CompanionVoiceIndicatorState {
        switch phase {
        case .connecting, .reconnecting:
            reset(); return .think
        case .live where isStandby || isInterrupted:
            reset(); return .idle
        case .live:
            if remoteLevel >= Self.speakingThreshold || voiceLineInProgress {
                speaking = true; quietSince = nil
            } else if speaking {
                let since = quietSince ?? now
                quietSince = since
                if now - since >= Self.speakingRelease { reset() }
            }
            return speaking ? .speak : .listen
        default:
            reset(); return .idle
        }
    }

    private mutating func reset() { speaking = false; quietSince = nil }
}

// MARK: Cache

/// Value-type bounded LRU with deterministic eviction order.
nonisolated struct CompanionBoundedLRU<Key: Hashable, Value> {
    let capacity: Int
    private(set) var values: [Key: Value] = [:]
    private(set) var order: [Key] = []
    init(capacity: Int) { precondition(capacity > 0); self.capacity = capacity }
    var count: Int { values.count }
    var keys: [Key] { order }
    func peek(_ key: Key) -> Value? { values[key] }
    mutating func value(for key: Key) -> Value? { guard let v = values[key] else { return nil }; touch(key); return v }
    @discardableResult mutating func set(_ value: Value, for key: Key) -> Value? {
        values[key] = value; touch(key)
        return order.count > capacity ? values.removeValue(forKey: order.removeFirst()) : nil
    }
    mutating func removeValues(forKeys keys: Set<Key>) {
        for key in keys { values.removeValue(forKey: key) }
        order.removeAll { keys.contains($0) }
    }
    @discardableResult mutating func removeAll() -> [Value] {
        let old = order.compactMap { values[$0] }; values.removeAll(); order.removeAll(); return old
    }
    private mutating func touch(_ key: Key) { if let i = order.firstIndex(of: key) { order.remove(at: i) }; order.append(key) }
}

/// Bounded LRU. `release` runs on every eviction and on `removeAll()` (unmount), so cached sprites or
/// textures are disposed rather than leaked. Never an unbounded map.
nonisolated final class CompanionVoiceLRU<Key: Hashable, Value> {
    // ARC-only teardown: values and a closure; no tasks or observers; see docs/isolated-deinit.md.
    nonisolated deinit {}
    let capacity: Int
    private var storage: CompanionBoundedLRU<Key, Value>
    private let release: (Value) -> Void
    init(capacity: Int, release: @escaping (Value) -> Void = { _ in }) {
        self.capacity = capacity; self.storage = .init(capacity: capacity); self.release = release
    }
    var count: Int { storage.count }
    var keys: [Key] { storage.keys }
    func value(for key: Key) -> Value? { storage.value(for: key) }
    func value(for key: Key, orInsert make: () -> Value) -> Value {
        if let v = storage.value(for: key) { return v }
        let v = make(); if let evicted = storage.set(v, for: key) { release(evicted) }; return v
    }
    func removeAll() { storage.removeAll().forEach(release) }
}
