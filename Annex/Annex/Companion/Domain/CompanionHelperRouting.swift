import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif
import Observation

nonisolated struct CompanionHelperRouting: Sendable, Equatable {
    typealias Labels = [String: [String: String]]
    struct Selection: Sendable, Equatable {
        var model: String
        var effort: String?
        var summary: String { [model, effort.map { "\($0) effort" }].compactMap { $0 }.joined(separator: ", ") }
    }
    struct Model: Identifiable, Sendable, Equatable {
        var id: String
        var label: String
        var efforts: [String]
    }
    struct Cell: Sendable, Equatable {
        var effective: Selection?
        var custom: Selection?
        var builtin: Selection?
        var source: String
        var state: String
        var staleReason: String?
        var fallback: String?
        var editable: Bool
        var follows: String? = nil
        var inheritanceSummary: String? { follows.map { "Same as \($0.capitalized)" } }
        var choiceSource: String { custom != nil ? "Custom" : inheritanceSummary ?? "Built-in" }
    }
    struct Provider: Sendable, Equatable {
        var autoEligible: Bool
        var autoCandidate = true
        var reason: String?
        var choicesSource: String?
        var choicesAsOf: String?
        var models: [Model]
        var cells: [String: Cell]
        var quota: CompanionHelperQuota?
        /// The model each selectable ID runs now, when the CLI reports it. Read only to match benchmarks.
        var resolvedModelIDs: [String: String] = [:]
        /// Nil on computers that don't report them.
        var enabled: Bool? = nil
        var available: Bool? = nil
    }
    struct Agent: Sendable, Equatable {
        var usable: Bool
        var reason: String? = nil
    }
    var revision: String
    var labels: Labels
    var providers: [String: Provider]
    var agent: Agent?
    var auto: CompanionHelperAuto?
    var autoBudgetPolicy: CompanionAutoBudgetPolicy?
    var serverTime: Date?
    var copilotAuto: Bool?
    var nextRefreshDelay: Double? { CompanionHelperQuota.nextRefreshDelay(providers.values.compactMap(\.quota)) }
    static func label(_ labels: Labels, family: String, code: String) -> String {
        labels[family]?[code] ?? labels["generic"]?["unknownCode"] ?? "Other"
    }
    func label(_ family: String, _ code: String) -> String { Self.label(labels, family: family, code: code) }
}

/// Codes in snapshots, with desktop-owned display text only in agent settings. No second context notice.
nonisolated struct CompanionHelperRoutingDecision: Sendable, Equatable {
    var mode: String
    var selection: CompanionRequestedRouting
    var reason: String
    var fallback: String?
    var summary: String?
    var displayReason: String?
    var displayFallback: String?
    var decidedAt: Date?
    var balanced = false
    var load: [String: Int] = [:]
    var quota: [String: CompanionHelperQuota] = [:]
    var skipped: [String: String] = [:]
    var warning: CompanionHelperStartWarning?
    var displayWarning: String?
    func reasonText(labels: CompanionHelperRouting.Labels) -> String {
        displayReason ?? CompanionHelperRouting.label(labels, family: "reason", code: reason)
    }
}

/// Held starts have no resolved choice. Show only the request's supplied fields.
nonisolated struct CompanionRequestedRouting: Sendable, Equatable {
    var provider: String?
    var model: String?
    var effort: String?
    var difficulty: String?
    var summary: String { [provider.map { CompanionProviderIdentity.label($0) }, model, effort.map { "\($0) effort" }, difficulty].compactMap { $0 }.joined(separator: " · ") }
}

nonisolated struct CompanionHelperRequestConsumed: Error, LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

/// Bounded per-host tombstones for answered or permanently refused helper requests (#1254).
/// Entries are never pruned solely because a snapshot omits them or because of a reconnect (#1237).
nonisolated struct CompanionConsumedHelperRequests: Sendable, Equatable {
    struct Entry: Sendable, Equatable {
        let requestKey: String
        let hostID: String
        let recordedAt: Date
        /// Used only to prefer already-expired entries during cap eviction; `retainUntil` governs pruning.
        let expiresAt: Date?
        /// Earliest time this tombstone may be pruned; merging never shortens it.
        let retainUntil: Date
    }

    static let defaultClockSkewMargin: TimeInterval = 300 // 5 minutes
    static let defaultRetention: TimeInterval = 3600 // 60 minutes
    static let defaultMaxPerHost = 256

    let clockSkewMargin: TimeInterval
    let retention: TimeInterval
    let maxPerHost: Int

    private var entries: [String: Entry] = [:]
    private var keysByHost: [String: [String]] = [:]

    init(clockSkewMargin: TimeInterval = Self.defaultClockSkewMargin,
         retention: TimeInterval = Self.defaultRetention,
         maxPerHost: Int = Self.defaultMaxPerHost) {
        self.clockSkewMargin = max(0, clockSkewMargin)
        self.retention = max(0, retention)
        self.maxPerHost = max(0, maxPerHost)
    }

    var count: Int { entries.count }
    var isEmpty: Bool { entries.isEmpty }
    func count(hostID: String) -> Int { keysByHost[hostID]?.count ?? 0 }

    func contains(_ requestKey: String) -> Bool {
        entries[requestKey] != nil
    }

    func contains(_ request: CompanionHelperRequest, at now: Date) -> Bool {
        guard let entry = entries[request.requestKey] else { return false }
        return !isPrunable(entry, at: now)
    }

    mutating func record(_ request: CompanionHelperRequest, listed: CompanionHelperRequest? = nil, at now: Date) {
        prune(at: now)
        guard maxPerHost > 0 else { return }
        let key = request.requestKey
        let incomingExpiresAt = listed.map { Self.mergedExpiresAt(request.expiresAt, $0.expiresAt) } ?? request.expiresAt
        if let existing = entries[key] {
            let incomingRetainUntil = retainDeadline(for: request.expiresAt, listed: listed?.expiresAt, hasListed: listed != nil, at: existing.recordedAt)
            entries[key] = Entry(
                requestKey: key,
                hostID: existing.hostID,
                recordedAt: existing.recordedAt,
                expiresAt: Self.mergedExpiresAt(existing.expiresAt, incomingExpiresAt),
                retainUntil: max(existing.retainUntil, incomingRetainUntil)
            )
            return
        }
        let retainUntil = retainDeadline(for: request.expiresAt, listed: listed?.expiresAt, hasListed: listed != nil, at: now)
        let hostID = request.hostID
        let entry = Entry(requestKey: key, hostID: hostID, recordedAt: now, expiresAt: incomingExpiresAt, retainUntil: retainUntil)
        guard !isPrunable(entry, at: now) else { return }
        entries[key] = entry
        var hostKeys = keysByHost[hostID] ?? []
        hostKeys.append(key)
        if hostKeys.count > maxPerHost {
            let excess = hostKeys.count - maxPerHost
            let ordered = hostKeys.enumerated().compactMap { offset, candidateKey -> (offset: Int, entry: Entry)? in
                guard let candidate = entries[candidateKey] else { return nil }
                return (offset, candidate)
            }.sorted { lhs, rhs in
                // Prefer already-expired entries first, then oldest-recorded entries.
                let lhsExpired = lhs.entry.expiresAt.map { $0 <= now } ?? false
                let rhsExpired = rhs.entry.expiresAt.map { $0 <= now } ?? false
                if lhsExpired != rhsExpired { return lhsExpired }
                if lhsExpired, let lhsExpiry = lhs.entry.expiresAt, let rhsExpiry = rhs.entry.expiresAt, lhsExpiry != rhsExpiry {
                    return lhsExpiry < rhsExpiry
                }
                if lhs.entry.recordedAt != rhs.entry.recordedAt {
                    return lhs.entry.recordedAt < rhs.entry.recordedAt
                }
                return lhs.offset < rhs.offset
            }
            let evicted = Set(ordered.prefix(excess).map(\.entry.requestKey))
            for evictedKey in evicted {
                entries.removeValue(forKey: evictedKey)
            }
            hostKeys.removeAll { evicted.contains($0) }
        }
        keysByHost[hostID] = hostKeys
    }

    mutating func remove(hostID: String) {
        guard let hostKeys = keysByHost.removeValue(forKey: hostID) else { return }
        for key in hostKeys {
            entries.removeValue(forKey: key)
        }
    }

    mutating func prune(at now: Date) {
        guard !entries.isEmpty else { return }
        var emptyHosts: [String] = []
        for (hostID, var hostKeys) in keysByHost {
            let originalCount = hostKeys.count
            hostKeys.removeAll { key in
                guard let entry = entries[key] else { return true }
                if isPrunable(entry, at: now) {
                    entries.removeValue(forKey: key)
                    return true
                }
                return false
            }
            if hostKeys.isEmpty {
                emptyHosts.append(hostID)
            } else if hostKeys.count != originalCount {
                keysByHost[hostID] = hostKeys
            }
        }
        for hostID in emptyHosts {
            keysByHost.removeValue(forKey: hostID)
        }
    }

    private func retainDeadline(for expiresAt: Date?, at anchor: Date) -> Date {
        if let expiresAt {
            return expiresAt.addingTimeInterval(clockSkewMargin)
        }
        return anchor.addingTimeInterval(retention)
    }

    private func retainDeadline(for requestExpiry: Date?, listed listedExpiry: Date?, hasListed: Bool, at anchor: Date) -> Date {
        let primary = retainDeadline(for: requestExpiry, at: anchor)
        guard hasListed else { return primary }
        return max(primary, retainDeadline(for: listedExpiry, at: anchor))
    }

    private static func mergedExpiresAt(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case (let a?, let b?): max(a, b)
        case (nil, _), (_, nil): nil
        }
    }

    private func isPrunable(_ entry: Entry, at now: Date) -> Bool {
        now >= entry.retainUntil
    }
}

/// How a `grant.answer` didn't go through. `gone` means the request no longer waits: drop its row.
/// `refused` means nothing changed and it still waits, so the user can try again or decline.
nonisolated enum CompanionGrantRequestError: Error, LocalizedError, Equatable {
    case gone(String)
    case refused(String)
    static let goneMessage = "This request has expired or was already answered."
    var errorDescription: String? { switch self { case .gone(let message), .refused(let message): message } }
    /// The desktop's refusal codes (`docs/mobile-control-v1.md` → grant.answer). Its message is a sentence; these stand in without one.
    static func message(code: String, message: String?) -> String {
        if let message, !message.isEmpty, message != code, message.first?.isUppercase == true { return message }
        switch code {
        case "grant_request_not_found": return goneMessage
        case "grant_answer_not_offered": return "This request doesn't take that answer. Allow or decline it."
        case "grant_answer_failed": return "Couldn’t save the permission. Try again, or decline it."
        default: return "The computer couldn’t take this answer. Try again."
        }
    }
}

/// A read-only helper-routing/quota snapshot holder that keeps its values after read failures.
@MainActor @Observable final class CompanionHelperPresetsScreen {
    private(set) var settings: CompanionHelperRouting?
    private(set) var error: String?
    private var readID = UUID()
    private(set) var refreshID = UUID()
    private(set) var receivedAt: ContinuousClock.Instant = .now // age stamp, not a timer; counts time asleep
    // SwiftUI may discard eager State candidates away from the main actor. This model owns no cleanup resources.
    nonisolated deinit {}
    func load(_ read: () async throws -> CompanionHelperRouting) async {
        let id = UUID()
        readID = id
        defer { if readID == id { refreshID = UUID() } }
        do {
            let fresh = try await read()
            guard readID == id else { return }
            settings = fresh; receivedAt = .now; error = nil
        } catch {
            guard readID == id, !Task.isCancelled, !(error is CancellationError) else { return }
            self.error = error.localizedDescription
        }
    }
}
