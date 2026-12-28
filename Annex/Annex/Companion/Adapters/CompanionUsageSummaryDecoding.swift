import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

extension CompanionUsageSummary {
    nonisolated init(json: AnnexJSON) throws {
        guard let days = usageCount(json["days"]), days == 1 || days == 7,
              let since = json["since"]?.nonEmptyString,
              case .array(let providers)? = json["providers"],
              case .array(let roles)? = json["roles"],
              case .array(let otherProviders)? = json["otherProviders"],
              let noLines = json["noLines"]?.boolOrNil, let linesRecorded = json["linesRecorded"]?.boolOrNil else {
            throw AnnexTransportError.malformedResponse
        }
        self.init(days: days, since: since,
                  coverageStart: json["coverageStart"]?.nonEmptyString,
                  partialHistory: json["partialHistory"]?.boolOrNil,
                  providers: try providers.map(CompanionUsageSummaryProvider.init(json:)),
                  roles: try roles.map(CompanionUsageRoleRow.init(json:)),
                  otherProviders: try otherProviders.map(OtherProvider.init(json:)),
                  noLines: noLines, linesRecorded: linesRecorded)
    }
}

extension CompanionUsageSummary.OtherProvider {
    nonisolated init(json: AnnexJSON) throws {
        guard let provider = json["provider"]?.nonEmptyString else { throw AnnexTransportError.malformedResponse }
        self.init(provider: provider, totals: try .init(json: json))
    }
}

extension CompanionUsageSummaryProvider {
    nonisolated init(json: AnnexJSON) throws {
        guard let id = json["id"]?.nonEmptyString, let name = json["name"]?.string,
              let kind = json["quotaKind"]?.string.flatMap(QuotaKind.init(rawValue:)) else {
            throw AnnexTransportError.malformedResponse
        }
        var quota = CompanionHelperQuota(json: json["quota"])
        quota?.projections = CompanionQuotaProjection.map(json: json["projections"])
        let windowReadAt: [String: Date]? = if case .object(let values)? = json["windowReadAt"] {
            values.compactMapValues { quotaDate($0) }
        } else { nil }
        let history: [CompanionProviderQuotaHistorySeries]? = if case .array(let values)? = json["quotaHistory"] {
            values.compactMap(CompanionProviderQuotaHistorySeries.init(json:))
        } else { nil }
        let roles: [CompanionUsageRoleRow]? = if case .array(let values)? = json["roles"] {
            try values.map(CompanionUsageRoleRow.init(json:))
        } else { nil }
        let usage = try json["usage"].flatMap { $0 == .null ? nil : try CompanionUsageRollupTotals(json: $0) }
        self.init(id: id, name: name, quotaKind: kind, quota: quota, windowReadAt: windowReadAt,
                  quotaHistory: history, usage: usage, roles: roles)
    }
}

extension CompanionUsageRollupTotals {
    nonisolated init(json: AnnexJSON) throws {
        guard let turns = usageCount(json["turns"]), let noUsage = usageCount(json["turnsWithoutUsage"]),
              let noID = usageCount(json["turnsWithoutId"]) else { throw AnnexTransportError.malformedResponse }
        self.init(turns: turns, turnsWithoutUsage: noUsage, turnsWithoutId: noID,
                  input: usageNumber(json["input"]), cachedInput: usageNumber(json["cachedInput"]),
                  cacheWrite: usageNumber(json["cacheWrite"]), output: usageNumber(json["output"]),
                  reasoning: usageNumber(json["reasoning"]), uncachedInput: usageNumber(json["uncachedInput"]),
                  missing: usageCounts(json["missing"]), sources: usageCounts(json["sources"]))
    }
}

extension CompanionUsageRoleRow {
    nonisolated init(json: AnnexJSON) throws {
        guard let role = json["role"]?.nonEmptyString else { throw AnnexTransportError.malformedResponse }
        self.init(role: role, totals: try .init(json: json))
    }
}

extension CompanionProviderQuotaHistorySeries {
    nonisolated init?(json: AnnexJSON) {
        guard let key = json["windowKey"]?.nonEmptyString, let label = json["label"]?.string,
              case .array(let samples)? = json["samples"] else { return nil }
        self.init(windowKey: key, label: label, group: json["group"]?.string,
                  samples: samples.compactMap(CompanionQuotaHistorySampleV2.init(json:)))
    }
}

extension CompanionQuotaHistorySampleV2 {
    nonisolated init?(json: AnnexJSON) {
        guard let at = usageNumber(json["at"]), Self.validTimestamp(at),
              let used = usageNumber(json["usedPercent"], allowsNegative: true) else { return nil }
        let reset = usageNumber(json["resetsAt"]).flatMap { Self.validTimestamp($0) ? $0 : nil }
        let activity = json["activity"].flatMap { raw -> Activity? in
            guard let fixed = usageCount(raw["fixedActive"]), let helpers = usageCount(raw["helperActive"]) else { return nil }
            return Activity(fixedActive: fixed, helperActive: helpers)
        }
        self.init(at: at, usedPercent: used, resetsAt: reset, limitReached: json["limitReached"]?.boolOrNil, activity: activity)
    }
}

private nonisolated func usageNumber(_ value: AnnexJSON?, allowsNegative: Bool = false) -> Double? {
    let number: Double
    switch value {
    case .integer(let integer)?: number = Double(integer)
    case .number(let decimal)?: number = decimal
    default: return nil
    }
    return number.isFinite && (allowsNegative || number >= 0) ? number : nil
}

private nonisolated func usageCount(_ value: AnnexJSON?) -> Int? {
    guard let integer = value?.integer, integer >= 0 else { return nil }
    return Int(exactly: integer)
}

private nonisolated func usageCounts(_ json: AnnexJSON?) -> [String: Int] {
    guard case .object(let values)? = json else { return [:] }
    return values.compactMapValues { usageCount($0) }
}
