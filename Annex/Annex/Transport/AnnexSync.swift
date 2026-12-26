import Foundation

/// Catching up cheaply after a break: a chat's missed events instead of its whole history, a socket that continues from
/// the last event instead of a snapshot, and a lease that keeps this phone's place while the app is in the background.
/// Each is used only when the desktop advertises it; a missing or unreadable block is off.
nonisolated public extension AnnexCapabilities {
    /// `chatDelta`: a chat read can ask for only the events after one it has.
    struct ChatDelta: Decodable, Sendable, Equatable {
        public let version: Int
        /// A matching `If-None-Match` is answered with an empty 304.
        public let supportsNotModified: Bool?
    }
    /// `wsResume`: a new socket can continue from an earlier one's last event.
    struct SocketResume: Decodable, Sendable, Equatable { public let version: Int }
    /// `backgroundLease`: the desktop keeps a backgrounded phone's session and holds its events.
    struct BackgroundLease: Decodable, Sendable, Equatable {
        public let version: Int
        public let defaultLeaseMs: Int?
        public let maxLeaseMs: Int?
    }
    /// `progressiveSnapshot`: a cold snapshot in two frames. The first has what the first screen shows; the second, sent
    /// once the desktop has read the rest, completes it. Later changes to one agent or project come as patches.
    struct ProgressiveSnapshot: Decodable, Sendable, Equatable {
        public let version: Int
        public let patches: [String]?
    }
    struct ConditionalGet: Decodable, Sendable, Equatable {
        public let version: Int
        public let routes: [String]?
    }
    struct Compression: Decodable, Sendable, Equatable {
        public let version: Int
        public let http: [String]?
        public let ws: [String]?
    }
    var supportsChatDelta: Bool { (chatDelta?.version ?? 0) >= 1 }
    var supportsSocketResume: Bool { (wsResume?.version ?? 0) >= 1 }
    var supportsBackgroundLease: Bool { (backgroundLease?.version ?? 0) >= 1 }
    var supportsProgressiveSnapshot: Bool { (progressiveSnapshot?.version ?? 0) >= 1 }
}

/// A read that may say "nothing changed since the ETag you sent".
nonisolated public struct AnnexConditionalRead: Sendable, Equatable {
    /// Nil when the desktop answered 304.
    public let value: AnnexJSON?
    public let etag: String?
    public init(value: AnnexJSON?, etag: String?) { self.value = value; self.etag = etag }
    /// For a read that sent no ETag, so must have an answer.
    var document: AnnexJSON {
        get throws { guard let value else { throw AnnexTransportError.malformedResponse }; return value }
    }
}

/// The last event a consumer has fully applied, and the desktop run it came from.
nonisolated public struct AnnexResumePoint: Sendable, Equatable {
    public let epoch: String
    public let sequence: Int64
    public init(epoch: String, sequence: Int64) { self.epoch = epoch; self.sequence = sequence }
}

/// A connection that continued without a snapshot. It arrives as one event with everything missed, however much that
/// is, so a long absence can't overflow the event stream and a replay cut short is never half applied.
nonisolated public struct AnnexResumption: Sendable, Equatable {
    public let epoch: String
    /// The event this continues from. `events` starts right after it.
    public let sinceSequence: Int64
    public let lastSequence: Int64
    /// The capability document this phone holds is still the desktop's.
    public let capabilitiesMatched: Bool
    /// The same socket came back from a background lease; the connection was never lost.
    public let socketSurvived: Bool
    public let events: [AnnexEnvelope]
    /// The last event before these that went out on `events()`. Later ones up to `sinceSequence` were terminal output,
    /// which has its own stream, so a consumer that applied this one has missed nothing.
    public let deliveredSequence: Int64
    /// The desktop filled places in the range without saying what was there. Usually those events weren't for this phone,
    /// but an agent that stopped takes everything it sent before with it, so its chat may have a hole.
    public let skippedEvents: Bool
    public init(epoch: String, sinceSequence: Int64, lastSequence: Int64, capabilitiesMatched: Bool = true,
                socketSurvived: Bool = false, events: [AnnexEnvelope] = [], deliveredSequence: Int64? = nil,
                skippedEvents: Bool = false) {
        self.epoch = epoch; self.sinceSequence = sinceSequence; self.lastSequence = lastSequence
        self.deliveredSequence = min(deliveredSequence ?? sinceSequence, sinceSequence)
        self.capabilitiesMatched = capabilitiesMatched; self.socketSurvived = socketSurvived; self.events = events
        self.skippedEvents = skippedEvents
    }
}

/// One offer to continue from an event, from the offer to the end of its replay. It works on its own copy of the cursor,
/// so nothing counts as received until the whole replay has arrived.
nonisolated struct AnnexResumeExchange: Sendable {
    enum Step: Equatable {
        /// Part of the exchange; nothing to deliver yet.
        case consumed
        /// Not part of it: handle the frame as usual.
        case unrelated
        case finished(AnnexResumption)
        /// The desktop can't continue from there. A snapshot follows on this socket, or is this very frame.
        case snapshotFollows(epoch: String?)
    }
    /// The desktop broke the exchange's rules; nothing from it can be trusted.
    struct Violation: Error {}
    static let maximumReplayBytes = 32 * 1024 * 1024

    private enum Phase { case offered, accepted, replaying }
    let epoch: String
    let sessionID: String
    let sinceSequence: Int64
    /// `client:foreground` on a socket that stayed open, rather than an offer in a new socket's request.
    let socketSurvived: Bool
    private var phase = Phase.offered
    private var toSequence: Int64
    private var capabilitiesMatched = true
    private var events: [AnnexEnvelope] = []
    private var skippedEvents = false
    private var bytes = 0
    private(set) var cursor: AnnexReplayCursor

    init(epoch: String, sessionID: String, cursor: AnnexReplayCursor, sinceSequence: Int64, socketSurvived: Bool) {
        self.epoch = epoch; self.sessionID = sessionID; self.sinceSequence = sinceSequence
        self.socketSurvived = socketSurvived; self.cursor = cursor; toSequence = sinceSequence
    }

    var isAnswered: Bool { phase != .offered }

    /// `live` is the connection's own cursor, which frames already on their way may have moved past the offer.
    mutating func accept(_ envelope: AnnexEnvelope, bytes count: Int, live: AnnexReplayCursor) throws -> Step {
        switch (envelope.type, phase) {
        case ("replay:gap", _): return .snapshotFollows(epoch: envelope.epoch)
        case (_, .offered) where envelope.isBaseline && !socketSurvived:
            return .snapshotFollows(epoch: envelope.epoch ?? (envelope.type == AnnexEnvelope.tier1Type ? envelope.payload?["epoch"]?.string : nil))
        case (_, .accepted) where envelope.isBaseline, (_, .replaying) where envelope.isBaseline: throw Violation()
        case ("resume:ok", .offered) where !socketSurvived:
            guard let payload = envelope.payload, payload["epoch"]?.string == epoch, payload["sessionId"]?.string == sessionID,
                  let to = payload["toSeq"]?.integer,
                  covers(from: payload["fromSeq"]?.integer, to: to, after: sinceSequence) else { throw Violation() }
            toSequence = to
            capabilitiesMatched = payload["capsMatched"] == .bool(true)
            cursor.resume(at: sinceSequence)
            phase = .accepted
            return .consumed
        case ("replay:start", .accepted),
             ("replay:start", .offered) where socketSurvived:
            if socketSurvived { cursor = live }
            guard envelope.epoch == epoch, let last = cursor.lastSequence,
                  covers(from: envelope.fromSeq, to: envelope.toSeq, after: sinceSequence),
                  // The replay may include more recent events, but cannot shorten the accepted range.
                  let to = envelope.toSeq, to >= toSequence, to >= last else { throw Violation() }
            toSequence = to
            phase = .replaying
            return .consumed
        case ("replay:end", .replaying):
            guard envelope.epoch == epoch, cursor.lastSequence == toSequence,
                  envelope.lastSeq == nil || envelope.lastSeq == toSequence else { throw Violation() }
            return .finished(.init(epoch: epoch, sinceSequence: sinceSequence, lastSequence: toSequence,
                                   capabilitiesMatched: capabilitiesMatched, socketSurvived: socketSurvived, events: events,
                                   skippedEvents: skippedEvents))
        case ("resume:ok", _), ("replay:start", _), ("replay:end", _): throw Violation()
        case (_, .accepted) where envelope.seq != nil || envelope.replayed == true: throw Violation()
        case (_, .replaying) where envelope.seq != nil:
            // A legacy baseline may not have given the cursor an epoch. This exchange always has one.
            guard envelope.epoch == nil || envelope.epoch == epoch, let sequence = envelope.seq, sequence <= toSequence else { throw Violation() }
            switch cursor.accept(envelope) {
            case .duplicate: return .consumed
            case .awaitSnapshot, .resync: throw Violation()
            case .deliver: break
            }
            bytes += count
            guard bytes <= Self.maximumReplayBytes else { throw Violation() }
            // The desktop fills the place of an event it no longer has or won't send, so the numbering has no holes.
            if envelope.type == "seq:skipped" { skippedEvents = true } else { events.append(envelope) }
            return .consumed
        case (_, .replaying) where envelope.replayed == true: throw Violation()
        default: return .unrelated
        }
    }

    /// Whether the announced range carries on from `after` with nothing left out. An empty one names `after` itself.
    private func covers(from: Int64?, to: Int64?, after: Int64) -> Bool {
        guard let from, let to, to >= after else { return false }
        return to == after ? from == after : from == after + 1
    }
}

/// `client:backgrounding` and `client:foreground`.
nonisolated enum AnnexLeaseFrame {
    static func backgrounding(sessionID: String, leaseMs: Int) throws -> Data {
        try frame("client:backgrounding", ["sessionId": .string(sessionID), "leaseMs": .integer(Int64(leaseMs))])
    }
    static func foreground(sessionID: String, sinceSequence: Int64) throws -> Data {
        try frame("client:foreground", ["sessionId": .string(sessionID), "sinceSeq": .integer(sinceSequence)])
    }
    private static func frame(_ type: String, _ payload: [String: AnnexJSON]) throws -> Data {
        try JSONEncoder().encode(AnnexJSON.object(["type": .string(type), "payload": .object(payload)]))
    }
    /// The desktop's own limits, which it applies anyway: at least 10 s and at most what it advertises (5 min).
    static func milliseconds(_ requested: Duration?, lease: AnnexCapabilities.BackgroundLease) -> Int {
        let wanted = requested.map { Int(clamping: $0.components.seconds) } .map { $0.multipliedReportingOverflow(by: 1000) }
            .map { $0.overflow ? Int.max : $0.partialValue } ?? lease.defaultLeaseMs ?? 180_000
        return max(10_000, min(wanted, lease.maxLeaseMs ?? 300_000))
    }
}
