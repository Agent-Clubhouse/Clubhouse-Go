import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport
@testable import CompanionDomain

/// Wave 1 binding for Domain 06 (`smart-routing-selection.feature`, `quota-pacing-and-reserves.feature`).
/// Fixture: `specs/fixtures/smart-routing-and-quota-pacing.json` (verbatim from Desktop `origin/main`).
///
/// Desktop computes smart-routing selection, reset-aware reserve enforcement, pacing assessments,
/// and burn projections. Go decodes and displays the host's reported routing decisions, reserves,
/// model-group buckets, unreadable windows, and projection currency on the host clock.
@Suite struct BehaviorSpec06SmartRoutingQuotaTests {
    private static let fixtureName = "smart-routing-and-quota-pacing.json"

    private static func isoString(_ ms: Int64) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date(timeIntervalSince1970: Double(ms) / 1_000))
    }

    private static func quotaJSON(from candidate: AnnexJSON) -> AnnexJSON {
        var obj: [String: AnnexJSON] = [
            "state": candidate["quotaState"] ?? .string("unknown")
        ]
        if let reason = candidate["quotaUnknownReason"] { obj["unknownReason"] = reason }
        if let limiting = candidate["quotaLimitingWindow"] { obj["limitingWindow"] = limiting }
        if let weekly = candidate["weekly"] {
            var w: [String: AnnexJSON] = [:]
            if let used = weekly["usedPercent"] { w["usedPercent"] = used }
            if let resetsMs = weekly["resetsAtMs"]?.integer { w["resetsAt"] = .string(isoString(resetsMs)) }
            obj["weekly"] = .object(w)
        }
        return .object(obj)
    }

    @Test func selectionDecisionsAndCandidateQuotasDecodeAccurately() throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let cases = try #require(BehaviorSpecFixtures.array(fixture["selection"]))
        #expect(cases.count == 7)

        for entry in cases {
            let inputs = try #require(entry["inputs"])
            let expected = try #require(entry["expected"])
            let candidates = try #require(BehaviorSpecFixtures.array(inputs["candidates"]))

            var quotaMap: [String: AnnexJSON] = [:]
            var loadMap: [String: AnnexJSON] = [:]
            for candidate in candidates {
                let key = try #require(candidate["key"]?.string)
                quotaMap[key] = Self.quotaJSON(from: candidate)
                if let load = candidate["load"] { loadMap[key] = load }
            }

            if let provider = expected["provider"]?.string, let reason = expected["reason"]?.string {
                var payload: [String: AnnexJSON] = [
                    "mode": .string("auto"),
                    "reason": .string(reason),
                    "resolved": .object(["provider": .string(provider)]),
                    "quota": .object(quotaMap),
                    "load": .object(loadMap)
                ]
                if let excluded = expected["excluded"] { payload["skipped"] = excluded }
                let decision = try #require(CompanionHelperRoutingDecision(json: .object(payload)))
                #expect(decision.selection.provider == provider)
                #expect(decision.reason == reason)
                if let excluded = expected["excluded"] {
                    for (key, value) in Self.object(excluded) {
                        #expect(decision.skipped[key] == value.string)
                    }
                }
                for key in BehaviorSpecFixtures.stringArray(expected["unmeasuredKeys"]) ?? [] {
                    let q = try #require(decision.quota[key])
                    #expect(q.state == "unknown")
                    #expect(q.weekly?.usedPercent == nil)
                }
                if reason == "lower_load" {
                    #expect(decision.load["claude-code"] == 2)
                    #expect(decision.load["codex-cli"] == 1)
                }
            } else {
                // Desktop excluded all candidates; Go still decodes each candidate's quota state & exclusion code.
                let excluded = try #require(expected["excluded"])
                #expect(excluded["claude-code"]?.string == "quota_near_limit")
                #expect(excluded["codex-cli"]?.string == "quota_exhausted")
                for (key, rawQuota) in quotaMap {
                    let decoded = try #require(CompanionHelperQuota(json: rawQuota))
                    if key == "claude-code" {
                        #expect(decoded.state == "near_limit")
                        #expect(decoded.weekly?.usedPercent == 95)
                    } else if key == "codex-cli" {
                        #expect(decoded.state == "exhausted")
                        #expect(decoded.limitingWindow == "weekly")
                    }
                }
            }
        }
    }

    @Test func distinctModelGroupsKeepIndependentWeeklyLimits() throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let entry = try #require(BehaviorSpecFixtures.array(fixture["buckets"])?.first)
        let inputs = try #require(entry["inputs"])
        let expected = try #require(entry["expected"])
        let nowMs = try #require(inputs["nowMs"]?.integer)
        let now = Date(timeIntervalSince1970: Double(nowMs) / 1_000)

        let buckets = try #require(BehaviorSpecFixtures.array(inputs["windows"])).map { window -> AnnexJSON in
            var obj: [String: AnnexJSON] = [:]
            if let group = window["group"] { obj["group"] = group }
            if let bucket = window["bucket"] { obj["bucket"] = bucket }
            if let w = window["window"] { obj["window"] = w }
            if let models = window["models"] { obj["models"] = models }
            if let used = window["usedPercent"] { obj["usedPercent"] = used }
            if let reached = window["limitReached"] { obj["limitReached"] = reached }
            if let resetsMs = window["resetsAt"]?.integer { obj["resetsAt"] = .string(Self.isoString(resetsMs)) }
            return .object(obj)
        }

        let quota = try #require(CompanionHelperQuota(json: .object([
            "state": expected["state"] ?? .string("known"),
            "asOf": .string(Self.isoString(nowMs)),
            "buckets": .array(buckets)
        ])))
        let grouped = quota.groupedPlanBars(now: now, providerID: "antigravity-cli")
        let geminiGroup = CompanionQuotaBar.antigravityGroupForModel(inputs["model"]?.string, groups: grouped.groups)
        #expect(geminiGroup == "Gemini Models")

        let expectedBars = try #require(BehaviorSpecFixtures.array(expected["bars"]))
        #expect(grouped.groups.count == expectedBars.count)
        let byName = Dictionary(uniqueKeysWithValues: grouped.groups.map { ($0.group, $0) })

        let claude = try #require(byName["Claude and GPT Models"])
        let gemini = try #require(byName["Gemini Models"])
        #expect(claude.isReached(now: now) == true)
        #expect(gemini.isReached(now: now) == false)
        #expect(claude.bars.first?.usedFill(now: now) == 100)
        #expect(gemini.bars.first?.usedFill(now: now) == expected["scopedUsedPercent"]?.int)
    }

    @Test func reserveBudgetPolicyAndWindowResetSemanticsMatchFixture() throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let cases = try #require(BehaviorSpecFixtures.array(fixture["budgetSelection"]))
        #expect(cases.count == 4)

        for entry in cases {
            let inputs = try #require(entry["inputs"])
            let expected = try #require(entry["expected"])
            let nowMs = try #require(inputs["now"]?.integer)
            let now = Date(timeIntervalSince1970: Double(nowMs) / 1_000)

            let budget = try #require(inputs["options"]?["budget"])
            let policy = try #require(CompanionAutoBudgetPolicy(json: .object([
                "version": .integer(1),
                "enabled": .bool(budget["mode"]?.string == "reset_aware"),
                "reserves": budget["reserves"] ?? .object([:])
            ])))
            #expect(policy.ceiling(for: "claude-code") == 80)

            if let ceilingBp = expected["ceilingBp"]?.int {
                #expect(policy.ceiling(for: "claude-code") == ceilingBp / 100)
            }

            let claude = try #require(BehaviorSpecFixtures.array(inputs["candidates"])?.first)
            let windows = try #require(BehaviorSpecFixtures.array(claude["budgetQuota"]?["windows"]))
            if let fiveHour = windows.first(where: { $0["name"]?.string == "fiveHour" }) {
                let resetsAt = Date(timeIntervalSince1970: Double(try #require(fiveHour["resetsAtMs"]?.integer)) / 1_000)
                let used = Double(try #require(fiveHour["usedBp"]?.integer)) / 100
                let model = CompanionHelperQuota.Window(usedPercent: used, resetsAt: resetsAt)
                if expected["excluded"]?["claude-code"]?.string == "quota_incomplete" {
                    // Window reset at or before `now` means the old reading cannot admit work until refreshed.
                    #expect(model.hasReset(now: now) == true)
                    #expect(model.usedFill(now: now) == nil)
                } else if expected["excluded"]?["claude-code"]?.string == "auto_reserve" {
                    #expect(expected["blockingWindow"]?.string == "fiveHour")
                    #expect(model.hasReset(now: now) == false)
                    #expect(model.usedFill(now: now) == 80)
                    #expect(CompanionQuotaBar.Severity(used: 80, reserveCeiling: policy.ceiling(for: "claude-code")) == .warning)
                } else {
                    #expect(expected["reason"]?.string == "reset_urgency")
                    #expect(model.hasReset(now: now) == false)
                    #expect(model.usedFill(now: now) == 5)
                }
            }
        }
    }

    @Test func unreadableShortWindowRemainsDistinctFromWeeklyOnlyPlan() throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let pacing = try #require(BehaviorSpecFixtures.array(fixture["pacing"]))
        #expect(pacing.count == 4)

        let unreadableCase = pacing[0]
        let weeklyOnlyCase = pacing[1]
        let weeklyResetMs = try #require(unreadableCase["inputs"]?["weekly"]?["resetsAtMs"]?.integer)
        let now = Date(timeIntervalSince1970: Double(try #require(unreadableCase["inputs"]?["now"]?.integer)) / 1_000)
        let resetsISO = Self.isoString(weeklyResetMs)

        // When the host reports fiveHour in `unreadableWindows`, Go keeps a 5-hour bar with unknown usage
        // instead of treating the provider as weekly-only.
        let withUnreadableFiveHour = try #require(CompanionHelperQuota(json: .object([
            "state": .string("known"),
            "weekly": .object(["usedPercent": .integer(30), "resetsAt": .string(resetsISO)]),
            "unreadableWindows": .array([.string("fiveHour")])
        ])))
        #expect(withUnreadableFiveHour.planBars.map(\.key) == ["weekly", "fiveHour"])
        let fiveHourBar = try #require(withUnreadableFiveHour.planBars.first { $0.key == "fiveHour" })
        #expect(fiveHourBar.usedFill(now: now) == nil)
        #expect(fiveHourBar.usedText(now: now) == "unknown")

        // A weekly-only plan omits fiveHour entirely.
        #expect(weeklyOnlyCase["expected"]?["mode"]?.string == "weekly_only")
        let weeklyOnly = try #require(CompanionHelperQuota(json: .object([
            "state": .string("known"),
            "weekly": .object(["usedPercent": .integer(30), "resetsAt": .string(resetsISO)])
        ])))
        #expect(weeklyOnly.planBars.map(\.key) == ["weekly"])
    }

    @Test func futureQuotaReadingStaysUnknownOnWireProjection() throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let entry = try #require(BehaviorSpecFixtures.array(fixture["quotaReadings"])?.first)
        let expected = try #require(entry["expected"])

        // Note: Desktop's internal `QuotaView` uses `incompleteWindows` and numeric ms `asOf`;
        // on the Annex wire, Desktop emits `state: "unknown"`, `unknownReason: "read_failed"`,
        // `asOf: null`, `weekly: null`, `fiveHour: null`, and `unreadableWindows: ["weekly"]`
        // (see Desktop `annex-mobile-contract.test.ts`).
        let incomplete = try #require(BehaviorSpecFixtures.stringArray(expected["incompleteWindows"]))
        let wireQuota = try #require(CompanionHelperQuota(json: .object([
            "state": expected["state"] ?? .null,
            "unknownReason": expected["unknownReason"] ?? .null,
            "asOf": expected["asOf"] ?? .null,
            "weekly": expected["weekly"] ?? .null,
            "fiveHour": expected["fiveHour"] ?? .null,
            "unreadableWindows": .array(incomplete.map(AnnexJSON.string))
        ])))
        #expect(wireQuota.state == "unknown")
        #expect(wireQuota.unknownReason == "read_failed")
        #expect(wireQuota.asOf == nil)
        #expect(wireQuota.weekly == nil)
        #expect(wireQuota.fiveHour == nil)
        #expect(wireQuota.unreadableWindows == ["weekly"])
        #expect(wireQuota.planBars.first?.usedText(now: Date(timeIntervalSince1970: 1_800_000_000)) == "unknown")
    }

    @Test func quotaProjectionExpiresAfterThirtyMinutesOnServerClock() throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let entry = try #require(BehaviorSpecFixtures.array(fixture["projections"])?.first)
        let inputs = try #require(entry["inputs"])
        let expected = try #require(entry["expected"])

        let nowMs = try #require(inputs["nowMs"]?.integer)
        let staleAtMs = try #require(inputs["staleAtMs"]?.integer)
        let resetsAtMs = try #require(inputs["resetsAtMs"]?.integer)
        let newestAtMs = try #require(expected["newestAt"]?.integer)
        let outcome = try #require(expected["outcome"]?.string)
        let leftPercent = try #require(expected["leftPercent"]?.integer)
        let lookback = try #require(inputs["lookback"]?.string)

        let projectionJSON: AnnexJSON = .object([
            "lookback": .string(lookback),
            "newestAt": .integer(newestAtMs),
            "outcome": .string(outcome),
            "leftPercent": .integer(leftPercent)
        ])
        let projection = try #require(CompanionQuotaProjection(json: projectionJSON))
        let now = Date(timeIntervalSince1970: Double(nowMs) / 1_000)
        let staleNow = Date(timeIntervalSince1970: Double(staleAtMs) / 1_000)

        #expect(projection.isCurrent(now: now) == expected["current"]?.boolOrNil)
        #expect(projection.isCurrent(now: staleNow) == expected["currentAfterAging"]?.boolOrNil)

        let quota = try #require(CompanionHelperQuota(json: .object([
            "state": .string("known"),
            "weekly": .object([
                "usedPercent": .integer(30),
                "resetsAt": .string(Self.isoString(resetsAtMs))
            ])
        ])))
        var withProjection = quota
        withProjection.projections = ["weekly": [projection]]
        let weeklyBar = try #require(withProjection.planBars.first { $0.key == "weekly" })
        #expect(weeklyBar.projectionTexts(now: now) == ["At the last 2 hours’ rate, projected ~50% used at reset"])
        #expect(weeklyBar.projectionTexts(now: staleNow).isEmpty)
    }

    private static func object(_ value: AnnexJSON) -> [String: AnnexJSON] {
        if case .object(let fields) = value { return fields }
        return [:]
    }
}
