import Foundation

/// Plan-limit bar formatting and pace calculation, aligned with desktop `usage-format.ts` and `quota-pace.ts`.
nonisolated struct CompanionQuotaBar: Identifiable, Sendable, Equatable {
    static let minuteSeconds: TimeInterval = 60
    static let hourSeconds: TimeInterval = 3_600
    static let daySeconds: TimeInterval = 86_400
    static let fiveHourWindowSeconds: TimeInterval = 5 * hourSeconds
    static let weeklyWindowSeconds: TimeInterval = 7 * daySeconds

    var key: String
    var label: String
    var limitName: String
    var group: String?
    var windowDuration: TimeInterval?
    var window: CompanionHelperQuota.Window
    /// The computer's projections for this window (its `quota-pace.ts` window key), in the order it sent them.
    var projections: [CompanionQuotaProjection] = []
    var models: [String]? { window.models }

    var id: String { key }

    /// One line per current projection, as the computer words them. None when usage is unknown, and
    /// none whose newest reading is too old on the computer's clock (`now` must be serverNow).
    func projectionTexts(now: Date) -> [String] {
        guard usedFill(now: now) != nil else { return [] }
        return projections.filter { $0.isCurrent(now: now) }.map { $0.text(limitName: limitName) }
    }

    func hasReset(now: Date) -> Bool { window.hasReset(now: now) }
    func usedFill(now: Date) -> Int? { window.usedFill(now: now) }
    func usedText(now: Date) -> String { window.usedText(now: now) }
    func resetText(now: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String? {
        window.resetText(now: now, locale: locale, timeZone: timeZone)
    }

    /// Share of the window already elapsed (0...100). Nil when window length or reset is unknown, or now is outside the window.
    func paceElapsedPercent(now: Date) -> Double? {
        guard let windowDuration, windowDuration > 0, windowDuration.isFinite,
              let resetsAt = window.resetsAt, resetsAt.timeIntervalSinceReferenceDate.isFinite else { return nil }
        let start = resetsAt.addingTimeInterval(-windowDuration)
        let elapsed = now.timeIntervalSince(start)
        guard elapsed.isFinite, elapsed >= 0, now < resetsAt else { return nil }
        return min(100, (elapsed / windowDuration) * 100)
    }

    /// VoiceOver description of the even-pace marker.
    func paceNote(now: Date) -> String? {
        paceElapsedPercent(now: now).map { "Even pace would be \(Int($0.rounded()))% used by now" }
    }

    enum Severity: Sendable, Equatable {
        case normal, warning, reached

        init(used: Int, reserveCeiling: Int?) {
            if used >= 100 { self = .reached }
            else if used >= min(80, reserveCeiling ?? 100) { self = .warning }
            else { self = .normal }
        }
    }

    struct WindowKind: Sendable, Equatable {
        var label: String
        var limitName: String
        var windowDuration: TimeInterval?
    }

    static func windowKind(_ name: String) -> WindowKind {
        switch name {
        case "weekly", "week":
            return .init(label: "Weekly", limitName: "weekly limit", windowDuration: weeklyWindowSeconds)
        case "5h", "fiveHour", "five_hour":
            return .init(label: "5-hour", limitName: "5-hour limit", windowDuration: fiveHourWindowSeconds)
        case "daily", "1d", "24h":
            return .init(label: "Daily", limitName: "daily limit", windowDuration: daySeconds)
        case "hourly":
            return .init(label: "Hourly", limitName: "hourly limit", windowDuration: hourSeconds)
        default:
            if let unit = name.last, ["m", "h", "d"].contains(unit),
               let count = Int(name.dropLast()), count > 0, String(count) == String(name.dropLast()) {
                let unitSeconds: TimeInterval = unit == "m" ? minuteSeconds : unit == "h" ? hourSeconds : daySeconds
                return .init(label: name, limitName: "\(name) limit", windowDuration: TimeInterval(count) * unitSeconds)
            }
            return .init(label: name, limitName: "\(name) limit", windowDuration: nil)
        }
    }

    /// Preserve provider order within a tier and show groups with a current reached flag last.
    static func groupPlanBars(_ bars: [Self], now: Date, providerID: String = "") -> CompanionGroupedQuotaBars {
        var ungrouped: [Self] = []
        var groups: [CompanionQuotaBarGroup] = []
        var indices: [String: Int] = [:]
        for bar in bars {
            guard let group = bar.group, !group.isEmpty else {
                ungrouped.append(bar)
                continue
            }
            if let index = indices[group] {
                groups[index].bars.append(bar)
            } else {
                indices[group] = groups.count
                groups.append(.init(group: group, bars: [bar]))
            }
        }
        let byReach = groups.filter { !$0.isReached(now: now) } + groups.filter { $0.isReached(now: now) }
        return .init(ungrouped: ungrouped, groups: orderProviderQuotaGroups(providerID, groups: byReach, now: now))
    }

    static func orderProviderQuotaGroups(_ providerID: String, groups: [CompanionQuotaBarGroup],
                                         now: Date) -> [CompanionQuotaBarGroup] {
        guard providerID == "antigravity-cli" else {
            return groups.filter { !$0.isReached(now: now) } + groups.filter { $0.isReached(now: now) }
        }
        let gemini = antigravityGroupForModel("gemini", groups: groups)
        let classified = groups.map { group in
            var group = group
            group.tier = group.group == gemini || group.group.lowercased().contains("gemini") ? .primary : .secondary
            return group
        }
        return classified.filter { $0.tier == .primary } + classified.filter { $0.tier == .secondary }
    }

    /// Match a pool name first, then public CLI membership, then the model family. Ambiguous
    /// membership leaves the model unscoped, as on Desktop.
    static func antigravityGroupForModel(_ model: String?, groups: [CompanionQuotaBarGroup]) -> String? {
        guard let model else { return nil }
        let normalized = normalizedModel(model)
        guard !normalized.isEmpty, normalized != "default" else { return nil }
        if let exact = groups.first(where: { $0.group.lowercased() == normalized }) { return exact.group }

        let input = modelTokens(normalized)
        let core = coreTokens(input)
        let memberships = Set(groups.filter { group in
            group.bars.flatMap { $0.models ?? [] }.contains { member in
                let entry = coreTokens(modelTokens(member))
                guard !core.isSubset(of: genericModelTokens), !entry.isSubset(of: genericModelTokens) else { return false }
                return normalized == normalizedModel(member) || entry.isSubset(of: input) || core.isSubset(of: entry)
            }
        }.map(\.group))
        if !memberships.isEmpty { return memberships.count == 1 ? memberships.first : nil }

        let families: [String]
        if normalized.range(of: "claude|opus|sonnet|haiku|fable", options: .regularExpression) != nil {
            families = ["claude"]
        } else if normalized.range(of: #"(^|[-_/:.\s(])(gpt|o\d)($|[-_/:.\s)\d])|openai|codex"#, options: .regularExpression) != nil {
            families = ["gpt", "openai"]
        } else if normalized.contains("gemini")
                    || normalized.range(of: #"(^|[-_/:.\s(])(orchestrator|antigravity|agy)($|[-_/:.\s)])"#, options: .regularExpression) != nil {
            families = ["gemini"]
        } else {
            guard let prefix = normalized.split(whereSeparator: { "-_/:.".contains($0) || $0.isWhitespace }).first,
                  prefix.count >= 3, !genericModelTokens.contains(String(prefix)) else { return nil }
            families = [String(prefix)]
        }
        let matches = Set(groups.map(\.group).filter { group in families.contains { group.lowercased().contains($0) } })
        return matches.count == 1 ? matches.first : nil
    }

    private static let genericModelTokens: Set<String> = [
        "model", "models", "pro", "flash", "mini", "preview", "latest", "default", "beta", "exp", "experimental", "chat", "code"
    ]
    private static let effortTokens: Set<String> = ["low", "medium", "high", "xhigh", "minimal", "fast", "max"]

    private static func normalizedModel(_ model: String) -> String {
        let lower = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasSuffix("[1m]") ? String(lower.dropLast(4)) : lower
    }

    private static func modelTokens(_ model: String) -> Set<String> {
        Set(normalizedModel(model).split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.map(String.init))
    }

    private static func coreTokens(_ tokens: Set<String>) -> Set<String> {
        tokens.filter { !effortTokens.contains($0) && !$0.allSatisfy(\.isNumber) }
    }
}

nonisolated struct CompanionQuotaBarGroup: Identifiable, Sendable, Equatable {
    enum Tier: Sendable, Equatable { case primary, secondary }
    var group: String
    var bars: [CompanionQuotaBar]
    var tier: Tier = .primary
    var id: String { group }

    func isReached(now: Date) -> Bool {
        bars.contains { $0.window.limitReached == true && !$0.hasReset(now: now) }
    }
}

nonisolated struct CompanionGroupedQuotaBars: Sendable, Equatable {
    var ungrouped: [CompanionQuotaBar]
    var groups: [CompanionQuotaBarGroup]

    var isEmpty: Bool { ungrouped.isEmpty && groups.isEmpty }
}

nonisolated extension CompanionHelperQuota {
    struct Bucket: Sendable, Equatable {
        var group: String?
        var bucket: String?
        var window: String?
        var reading: Window

        var models: [String]? { reading.models }
        var groupText: String { readable(group) ?? "Unknown group" }
        var bucketText: String { readable(bucket) ?? "Unknown bucket" }
        var windowText: String { readable(window) ?? "Unknown window" }
        private func readable(_ value: String?) -> String? {
            value.flatMap { $0.allSatisfy(\.isWhitespace) ? nil : $0 }
        }
        func usedFill(now: Date) -> Int? { reading.usedFill(now: now) }
        func usedText(now: Date) -> String { reading.usedText(now: now) }
        func resetText(now: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String? {
            reading.resetText(now: now, locale: locale, timeZone: timeZone)
        }
    }

    struct BucketGroup: Sendable, Equatable {
        var name: String
        var buckets: [Bucket]
    }

    var bucketGroups: [BucketGroup] {
        var groups: [BucketGroup] = []
        var indices: [String?: Int] = [:]
        for bucket in buckets {
            if let index = indices[bucket.group] { groups[index].buckets.append(bucket) }
            else {
                indices[bucket.group] = groups.count
                groups.append(.init(name: bucket.groupText, buckets: [bucket]))
            }
        }
        return groups
    }

    /// Normalize every reported window into bars matching desktop `quotaBars`.
    var planBars: [CompanionQuotaBar] {
        if !buckets.isEmpty {
            var orderedGroups: [String] = []
            var byGroup: [String: [(offset: Int, bucket: Bucket)]] = [:]
            for (offset, bucket) in buckets.enumerated() {
                let name = bucket.groupText
                if byGroup[name] == nil { orderedGroups.append(name) }
                byGroup[name, default: []].append((offset, bucket))
            }
            return orderedGroups.flatMap { groupName -> [CompanionQuotaBar] in
                let inGroup = byGroup[groupName] ?? []
                let mapped = inGroup.map { entry -> (offset: Int, bar: CompanionQuotaBar) in
                    let bucket = entry.bucket
                    let kind = CompanionQuotaBar.windowKind(bucket.windowText)
                    let shared = inGroup.filter { $0.bucket.windowText == bucket.windowText }.count > 1
                    let label = shared ? "\(kind.label), \(bucket.bucketText)" : kind.label
                    let key = "bucket:\(groupName)|\(bucket.windowText)|\(bucket.bucketText)|\(entry.offset)"
                    // The computer keys a bucket's readings by its own group, window and bucket names.
                    let projectionKey = "bucket:\(bucket.group ?? "")|\(bucket.window ?? "")|\(bucket.bucket ?? "")"
                    return (entry.offset, CompanionQuotaBar(key: key, label: label, limitName: kind.limitName,
                                                            group: groupName, windowDuration: kind.windowDuration, window: bucket.reading,
                                                            projections: projections[projectionKey] ?? []))
                }
                return mapped.sorted { lhs, rhs in
                    let lDur = lhs.bar.windowDuration ?? 0
                    let rDur = rhs.bar.windowDuration ?? 0
                    if lDur != rDur { return lDur > rDur }
                    return lhs.offset < rhs.offset
                }.map(\.bar)
            }
        }

        var bars: [CompanionQuotaBar] = []
        if let weekly {
            bars.append(.init(key: "weekly", label: "Weekly", limitName: "weekly limit",
                              windowDuration: CompanionQuotaBar.weeklyWindowSeconds, window: weekly,
                              projections: projections["weekly"] ?? []))
        } else if unreadableWindows.contains("weekly") {
            bars.append(.init(key: "weekly", label: "Weekly", limitName: "weekly limit",
                              windowDuration: CompanionQuotaBar.weeklyWindowSeconds, window: .init()))
        }
        if let fiveHour {
            bars.append(.init(key: "fiveHour", label: "5-hour", limitName: "5-hour limit",
                              windowDuration: CompanionQuotaBar.fiveHourWindowSeconds, window: fiveHour,
                              projections: projections["fiveHour"] ?? []))
        } else if unreadableWindows.contains("fiveHour") {
            bars.append(.init(key: "fiveHour", label: "5-hour", limitName: "5-hour limit",
                              windowDuration: CompanionQuotaBar.fiveHourWindowSeconds, window: .init()))
        }
        for model in modelWindows {
            let cap = model.name.isEmpty ? model.name : model.name.prefix(1).uppercased() + model.name.dropFirst()
            bars.append(.init(key: "model:\(model.name)", label: "Weekly, \(cap)", limitName: "\(cap) weekly limit",
                              windowDuration: CompanionQuotaBar.weeklyWindowSeconds, window: model.window,
                              projections: projections["model:\(model.name)"] ?? []))
        }
        for (index, other) in otherWindows.enumerated() {
            bars.append(.init(key: "other:\(index)", label: "Other limit", limitName: "limit",
                              windowDuration: nil, window: other))
        }
        for code in unreadableWindows where code != "weekly" && code != "fiveHour" {
            let kind = CompanionQuotaBar.windowKind(code)
            bars.append(.init(key: "unreadable:\(code)", label: kind.label, limitName: kind.limitName,
                              windowDuration: kind.windowDuration, window: .init()))
        }
        return bars
    }

    func groupedPlanBars(now: Date, providerID: String = "") -> CompanionGroupedQuotaBars {
        CompanionQuotaBar.groupPlanBars(planBars, now: now, providerID: providerID)
    }

    /// "as of just now", "as of 2m ago", "as of 3h ago", "as of 3d ago".
    static func asOfText(asOf: Date?, now: Date) -> String? {
        guard let asOf, asOf.timeIntervalSinceReferenceDate.isFinite,
              now.timeIntervalSinceReferenceDate.isFinite else { return nil }
        let age = now.timeIntervalSince(asOf)
        guard age.isFinite else { return nil }
        if age < CompanionQuotaBar.minuteSeconds { return "as of just now" }
        if age < CompanionQuotaBar.hourSeconds { return "as of \(Int(floor(age / CompanionQuotaBar.minuteSeconds)))m ago" }
        if age < 2 * CompanionQuotaBar.daySeconds { return "as of \(Int(floor(age / CompanionQuotaBar.hourSeconds)))h ago" }
        return "as of \(Int(floor(age / CompanionQuotaBar.daySeconds)))d ago"
    }

    /// Computer clock plus continuous elapsed time since receipt, or nil when no server clock was supplied.
    /// The phone's wall clock never determines freshness.
    /// `ContinuousClock` ages the reading (counting time asleep); nothing waits on it.
    static func serverNow(serverTime: Date?, receivedAt: ContinuousClock.Instant?,
                          currentInstant: ContinuousClock.Instant = .now) -> Date? {
        guard let serverTime, let receivedAt else { return nil }
        let parts = receivedAt.duration(to: currentInstant).components
        let elapsed = max(0, Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
        return serverTime.addingTimeInterval(elapsed)
    }

    enum TimestampDisplay: Sendable, Equatable {
        case asOf(String)
        case readAt(String)
        case ageUnavailable
    }

    /// Single timestamp line for a quota reading:
    /// - `asOf` only when `receivedAt != nil`, `serverTime != nil`, and `!showsReadingDate`.
    /// - Otherwise `readAt` when `asOf` is present.
    /// - Otherwise `ageUnavailable` for live readings without a timestamp, or `nil` for undated historical readings.
    /// `ContinuousClock` ages the reading (counting time asleep); nothing waits on it.
    static func timestampLine(asOf: Date?, serverTime: Date?, receivedAt: ContinuousClock.Instant?,
                              showsReadingDate: Bool, currentInstant: ContinuousClock.Instant = .now,
                              locale: Locale = .current, timeZone: TimeZone = .current) -> TimestampDisplay? {
        if let now = serverNow(serverTime: serverTime, receivedAt: receivedAt, currentInstant: currentInstant),
           !showsReadingDate {
            if let text = asOfText(asOf: asOf, now: now) {
                return .asOf(text)
            }
            return .ageUnavailable
        }
        if let asOf, asOf.timeIntervalSinceReferenceDate.isFinite {
            let formatted = asOf.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale, timeZone: timeZone))
            return .readAt("Read at \(formatted)")
        }
        return receivedAt != nil ? .ageUnavailable : nil
    }
}

nonisolated extension CompanionHelperQuota.Window {
    /// A reading from before its window's reset says nothing about the window now.
    func hasReset(now: Date) -> Bool {
        guard let resetsAt, resetsAt.timeIntervalSinceReferenceDate.isFinite else { return false }
        return resetsAt <= now
    }

    /// Percent used (0 = fresh, 100 = depleted), or nil when unknown or reset.
    func usedFill(now: Date) -> Int? {
        if hasReset(now: now) { return nil }
        if limitReached == true { return 100 }
        guard let usedPercent, usedPercent.isFinite else { return nil }
        return Int(min(100, max(0, usedPercent)).rounded())
    }

    /// "62% used", "100% used (Limit reached)", or "unknown".
    func usedText(now: Date) -> String {
        guard let used = usedFill(now: now) else { return "unknown" }
        return limitReached == true ? "100% used (Limit reached)" : "\(used)% used"
    }

    /// "Resets Mon, 9:00 AM", including month and day when more than a week away, or "Reset since this reading".
    func resetText(now: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String? {
        guard let resetsAt, resetsAt.timeIntervalSinceReferenceDate.isFinite else { return nil }
        if hasReset(now: now) { return "Reset since this reading" }
        let far = resetsAt.timeIntervalSince(now) > 7 * CompanionQuotaBar.daySeconds
        let style: Date.FormatStyle = far
            ? Date.FormatStyle(locale: locale, timeZone: timeZone).weekday(.abbreviated).month(.abbreviated).day().hour().minute()
            : Date.FormatStyle(locale: locale, timeZone: timeZone).weekday(.abbreviated).hour().minute()
        return "Resets " + resetsAt.formatted(style)
    }
}
