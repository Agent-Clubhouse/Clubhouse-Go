import Foundation

/// Computer-local token attribution and provider plan limits. The day range is UTC.
nonisolated struct CompanionUsageSummary: Sendable, Equatable {
    struct OtherProvider: Identifiable, Sendable, Equatable {
        var provider: String
        var totals: CompanionUsageRollupTotals
        var id: String { provider }
    }

    var days: Int
    var since: String
    var providers: [CompanionUsageSummaryProvider]
    var roles: [CompanionUsageRoleRow]
    var otherProviders: [OtherProvider]
    var noLines: Bool
    var linesRecorded: Bool
}

nonisolated struct CompanionUsageSummaryProvider: Identifiable, Sendable, Equatable {
    enum QuotaKind: String, Sendable { case reader, unknown }

    var id: String
    var name: String
    var quotaKind: QuotaKind
    var quota: CompanionHelperQuota?
    var windowReadAt: [String: Date]?
    var quotaHistory: [CompanionProviderQuotaHistorySeries]?
    var usage: CompanionUsageRollupTotals?
    /// Nil means the Desktop did not supply provider-scoped attribution.
    var roles: [CompanionUsageRoleRow]?
}

nonisolated struct CompanionUsageRollupTotals: Sendable, Equatable {
    var turns: Int
    var turnsWithoutUsage: Int
    var turnsWithoutId: Int
    var input: Double?
    var cachedInput: Double?
    var cacheWrite: Double?
    var output: Double?
    var reasoning: Double?
    var uncachedInput: Double?
    var missing: [String: Int]
    var sources: [String: Int]

    var summaryText: String {
        guard turns > 0 else { return "No usage logged" }
        let cached = cachedInput.map { " (\($0.formatted()) cached)" } ?? ""
        var text = "\(turns.formatted()) \(turns == 1 ? "turn" : "turns"), "
            + "\(tokens(input)) input\(cached), \(tokens(output)) output, \(tokens(reasoning)) reasoning"
        if let cacheWrite { text += ", \(tokens(cacheWrite)) cache write" }
        if turnsWithoutUsage > 0 { text += ". \(turnsWithoutUsage.formatted()) reported no usage" }
        if turnsWithoutId > 0 {
            text += ". \(turnsWithoutId.formatted()) \(turnsWithoutId == 1 ? "turn" : "turns") without an ID may be counted twice"
        }
        return text
    }

    private func tokens(_ value: Double?) -> String {
        value?.formatted() ?? "unknown"
    }
}

nonisolated struct CompanionUsageRoleRow: Identifiable, Sendable, Equatable {
    var role: String
    var totals: CompanionUsageRollupTotals
    var id: String { role }
    var label: String {
        switch role {
        case "dispatcher": "Dispatcher"
        case "orchestrator": "Orchestrators"
        case "helper": "Helpers"
        case "quick": "Quick agents"
        case "agent": "Other agents"
        case "unknown": "Not yet identified"
        default: role
        }
    }
}

nonisolated struct CompanionProviderQuotaHistorySeries: Identifiable, Sendable, Equatable {
    var windowKey: String
    var label: String
    var group: String?
    var samples: [CompanionQuotaHistorySampleV2]
    var id: String { windowKey }
    var title: String { [group, label].compactMap { $0 }.joined(separator: " · ") }
}

nonisolated struct CompanionQuotaHistorySampleV2: Sendable, Equatable {
    struct Activity: Sendable, Equatable {
        var fixedActive: Int
        var helperActive: Int
    }
    /// Unix milliseconds, as sent by Desktop.
    var at: Double
    var usedPercent: Double
    var resetsAt: Double?
    var limitReached: Bool?
    var activity: Activity?

    static func validTimestamp(_ value: Double) -> Bool {
        // Match the time range that can be represented in Desktop's Date.
        value.isFinite && (0...8.64e15).contains(value)
    }
}

nonisolated struct CompanionUsageBurnHistory: Sendable, Equatable {
    struct Point: Sendable, Equatable {
        var at: Date
        var usedPercent: Double
        var limitReached: Bool
    }

    static let duration = 15 * CompanionQuotaBar.daySeconds
    private static let resetToleranceMilliseconds = 5 * CompanionQuotaBar.minuteSeconds * 1_000

    var segments: [[Point]] = []
    var resetMarkers: [Date] = []
    var points: [Point] { segments.flatMap { $0 } }

    init(samples: [CompanionQuotaHistorySampleV2]) {
        let ordered = samples.filter { CompanionQuotaHistorySampleV2.validTimestamp($0.at) && $0.usedPercent.isFinite }
            .sorted { $0.at < $1.at }
        guard let latest = ordered.last else { return }
        let recent = ordered.drop { $0.at < latest.at - Self.duration * 1_000 }
        var previous: CompanionQuotaHistorySampleV2?
        for sample in recent {
            let point = Point(at: Self.date(sample.at), usedPercent: min(100, max(0, sample.usedPercent)),
                              limitReached: sample.limitReached == true)
            if let previous {
                let oldReset = Self.validReset(previous.resetsAt)
                let newReset = Self.validReset(sample.resetsAt)
                if Self.sameReset(oldReset, newReset) {
                    segments[segments.count - 1].append(point)
                } else {
                    segments.append([point])
                    // Prefer the reported boundary when it falls between the readings.
                    let boundary = oldReset.flatMap { (previous.at...sample.at).contains($0) ? $0 : nil }
                    resetMarkers.append(Self.date(boundary ?? sample.at))
                }
            } else {
                segments.append([point])
            }
            previous = sample
        }
    }

    private static func date(_ milliseconds: Double) -> Date {
        Date(timeIntervalSince1970: milliseconds / 1_000)
    }

    private static func validReset(_ value: Double?) -> Double? {
        value.flatMap { CompanionQuotaHistorySampleV2.validTimestamp($0) ? $0 : nil }
    }

    private static func sameReset(_ previous: Double?, _ current: Double?) -> Bool {
        guard let previous, let current else { return previous == current }
        return abs(previous - current) <= resetToleranceMilliseconds
    }
}
