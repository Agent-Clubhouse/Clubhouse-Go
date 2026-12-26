import Foundation

nonisolated public struct AnnexBackoff: Sendable {
    public let initialSeconds: Double
    public let maximumSeconds: Double
    public init(initialSeconds: Double = 0.5, maximumSeconds: Double = 30) {
        self.initialSeconds = initialSeconds.isFinite ? max(0.05, initialSeconds) : 0.5
        self.maximumSeconds = maximumSeconds.isFinite ? max(self.initialSeconds, maximumSeconds) : 30
    }
    /// Equal jitter avoids synchronized reconnect storms without an immediate retry loop.
    public func delay(attempt: Int, randomUnit: Double = Double.random(in: 0...1)) -> Double {
        let ceiling = min(maximumSeconds, initialSeconds * pow(2, Double(min(30, max(0, attempt - 1)))))
        let random = randomUnit.isFinite ? min(1, max(0, randomUnit)) : 0.5
        return ceiling * (0.5 + random * 0.5)
    }
    /// The desktop has to change before it can work: send a smaller snapshot, or be updated. Avoid repeatedly
    /// downloading the same answer; jitter starts at the ordinary backoff ceiling.
    public func delayUntilDesktopChanges(randomUnit: Double = Double.random(in: 0...1)) -> Double {
        let random = randomUnit.isFinite ? min(1, max(0, randomUnit)) : 0.5
        return maximumSeconds * (1 + random * 0.5)
    }
}

/// Cursor belongs to one host connection, never shared among hosts. Snapshot
/// connection boundaries are authoritative; refreshes never rewind it.
/// A reconnect requests history refresh explicitly;
/// global Annex seq is distinct from chat's per-session seq.
nonisolated public struct AnnexReplayCursor: Sendable {
    public private(set) var lastSequence: Int64?
    public private(set) var epoch: String?
    private var needsSnapshot = true
    public init() {}
    public mutating func beginConnection() { needsSnapshot = true }
    /// Continues from an event both sides hold, instead of a snapshot.
    public mutating func resume(at sequence: Int64) { lastSequence = sequence; needsSnapshot = false }
    /// Goes back to the last event the consumer applied. Events after it are asked for again.
    mutating func rewind(to sequence: Int64) { lastSequence = min(sequence, lastSequence ?? sequence) }
    public enum Decision: Equatable, Sendable { case deliver, duplicate, awaitSnapshot, resync(AnnexResyncReason) }
    public mutating func accept(_ envelope: AnnexEnvelope) -> Decision {
        if envelope.isBaseline {
            guard let sequence = envelope.snapshotSequence, sequence >= 0 else { return .resync(.sequenceGap) }
            // A progressive snapshot carries the desktop run inside Tier 1, not on its envelope.
            let nextEpoch = envelope.epoch ?? (envelope.type == AnnexEnvelope.tier1Type ? envelope.payload?["epoch"]?.string : nil)
            if !needsSnapshot, let lastSequence {
                if let nextEpoch, let epoch, nextEpoch != epoch { return .resync(.serverRestart) }
                if sequence < lastSequence { return .duplicate }
                // A catalog snapshot does not contain chat deltas. Keep the
                // previous cursor so replay can recover every skipped event.
                if sequence > lastSequence { return .resync(.sequenceGap) }
                return .deliver
            }
            needsSnapshot = false
            let restarted = (nextEpoch != nil && epoch != nil && nextEpoch != epoch)
                || lastSequence.map { sequence < $0 } == true
            lastSequence = sequence
            epoch = nextEpoch
            return restarted ? .resync(.serverRestart) : .deliver
        }
        if envelope.type == "replay:gap" { return .resync(.replayGap) }
        // A connection has no event baseline until its first snapshot. Keep the
        // previous connection's checkpoint intact; mobile:replay will recover
        // sequenced events beyond the authoritative new snapshot.
        if needsSnapshot, envelope.seq != nil { return .awaitSnapshot }
        if let nextEpoch = envelope.epoch, let epoch, nextEpoch != epoch { return .resync(.serverRestart) }
        guard let seq = envelope.seq else { return .deliver }
        guard seq >= 0 else { return .resync(.sequenceGap) }
        if let lastSequence {
            if seq <= lastSequence { return .duplicate }
            if seq - lastSequence > 1 { return .resync(.sequenceGap) }
        }
        lastSequence = seq
        return .deliver
    }
}
