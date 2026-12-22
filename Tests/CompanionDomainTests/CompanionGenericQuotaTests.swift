import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@MainActor struct CompanionGenericQuotaTests {
    private let locale = Locale(identifier: "en_US_POSIX")
    private let zone = TimeZone(secondsFromGMT: 0)!
    private let now = Date(timeIntervalSince1970: 1_796_472_000) // 2026-12-05T12:00:00Z

    @Test func antigravityWithoutPresetsAndFutureCLIKeepEveryGroupAndWindow() throws {
        let page = try CompanionPreviewService.genericQuotaPage()
        let provider = try #require(page.providers["antigravity-cli"])
        #expect(provider.cells.isEmpty && !provider.autoEligible)
        let quota = try #require(provider.quota)
        #expect(quota.buckets.count == 4)
        #expect(quota.bucketGroups.map(\.name) == ["Gemini Models", "Claude and GPT models"])
        #expect(quota.bucketGroups.map { $0.buckets.count } == [3, 1])
        #expect(quota.buckets.map(\.window) == ["weekly", "daily", "hourly", "rolling_moon"])
        #expect(quota.buckets.first?.reading.usedPercent == 4)
        #expect(quota.buckets.first?.models == ["gemini"])
        #expect(quota.planBars.first?.models == ["gemini"])
        #expect(quota.buckets[1].models == nil)
        #expect(quota.buckets.first?.reading.resetsAt == Date(timeIntervalSince1970: 1_800_000_000))
        let future = try #require(page.providers["future-cli"]?.quota)
        #expect(future.buckets.first?.group == "Future group")
        #expect(future.buckets.first?.window == "new_window")
        #expect(future.buckets.first?.reading.usedPercent == 37.5)
        #expect(page.providers["unknown-cli"]?.quota == nil)
    }

    @Test func malformedAndNullMeasurementsStayUnknownWithoutDroppingTheirRows() throws {
        for value: AnnexJSON in [.null, .string("4"), .bool(false), .number(-1), .number(101), .number(.infinity), .number(.nan)] {
            let q = try #require(CompanionHelperQuota(json: .object(["state": .string("known"), "buckets": .array([
                .object(["group": .string("Group"), "bucket": .string("Bucket"), "window": .string("weekly"), "usedPercent": value, "resetsAt": .string("unreadable")])
            ])])))
            let b = try #require(q.buckets.first)
            #expect(b.reading.usedPercent == nil && b.reading.resetsAt == nil)
            #expect(b.usedFill(now: now) == nil)
            #expect(b.usedText(now: now) == "unknown")
            #expect(b.resetText(now: now, locale: locale, timeZone: zone) == nil)
        }
        let q = try #require(CompanionHelperQuota(json: .object(["state": .string("known"), "buckets": .array([
            .object([:]), .null, .object(["group": .null, "bucket": .null, "window": .null, "usedPercent": .null, "resetsAt": .null])
        ])])))
        #expect(q.buckets.count == 3)
        #expect(q.bucketGroups.count == 1)
        for b in q.buckets {
            #expect(b.groupText == "Unknown group" && b.bucketText == "Unknown bucket" && b.windowText == "Unknown window")
            #expect(b.usedText(now: now) == "unknown")
        }
        for buckets: AnnexJSON? in [nil, .null, .string("unreadable")] {
            var raw: [String: AnnexJSON] = ["state": .string("unknown")]
            raw["buckets"] = buckets
            let missing = try #require(CompanionHelperQuota(json: .object(raw)))
            #expect(missing.buckets.isEmpty && missing.bucketGroups.isEmpty)
        }
    }

    @Test func usedFormattingMatchesDesktopIncludingEdgeCases() {
        let futureReset = now.addingTimeInterval(2 * CompanionQuotaBar.daySeconds)
        let pastReset = now.addingTimeInterval(-1)

        // Normal readings: rounded whole percent used.
        let rounded = CompanionHelperQuota.Window(usedPercent: 61.6, resetsAt: futureReset)
        #expect(rounded.usedFill(now: now) == 62)
        #expect(rounded.usedText(now: now) == "62% used")

        let zeroUsed = CompanionHelperQuota.Window(usedPercent: 0, resetsAt: futureReset)
        #expect(zeroUsed.usedFill(now: now) == 0)
        #expect(zeroUsed.usedText(now: now) == "0% used")

        let fullUsed = CompanionHelperQuota.Window(usedPercent: 100, resetsAt: futureReset)
        #expect(fullUsed.usedFill(now: now) == 100)
        #expect(fullUsed.usedText(now: now) == "100% used")

        // Limit reached: fill is 100, text marks the limit reached, even if usedPercent < 100 or nil.
        let reachedWithPercent = CompanionHelperQuota.Window(usedPercent: 10, resetsAt: futureReset, limitReached: true)
        #expect(reachedWithPercent.usedFill(now: now) == 100)
        #expect(reachedWithPercent.usedText(now: now) == "100% used (Limit reached)")

        let reachedWithNil = CompanionHelperQuota.Window(usedPercent: nil, resetsAt: futureReset, limitReached: true)
        #expect(reachedWithNil.usedFill(now: now) == 100)
        #expect(reachedWithNil.usedText(now: now) == "100% used (Limit reached)")

        // Null / nonfinite: nil fill, "unknown" text (never 0%).
        for bad in [nil, Double.nan, Double.infinity, -Double.infinity] {
            let w = CompanionHelperQuota.Window(usedPercent: bad, resetsAt: futureReset)
            #expect(w.usedFill(now: now) == nil)
            #expect(w.usedText(now: now) == "unknown")
        }

        // Above 100 and below 0 clamp to 0...100 rather than producing negative or >100 values.
        let above100 = CompanionHelperQuota.Window(usedPercent: 105, resetsAt: futureReset)
        #expect(above100.usedFill(now: now) == 100)
        #expect(above100.usedText(now: now) == "100% used")

        let wayAbove100 = CompanionHelperQuota.Window(usedPercent: Double.greatestFiniteMagnitude, resetsAt: futureReset)
        #expect(wayAbove100.usedFill(now: now) == 100)
        #expect(wayAbove100.usedText(now: now) == "100% used")

        let below0 = CompanionHelperQuota.Window(usedPercent: -5, resetsAt: futureReset)
        #expect(below0.usedFill(now: now) == 0)
        #expect(below0.usedText(now: now) == "0% used")

        // Reset passed: reading is stale -> nil fill, "unknown" text, "Reset since this reading", even if limitReached.
        let resetPassed = CompanionHelperQuota.Window(usedPercent: 41, resetsAt: pastReset)
        #expect(resetPassed.hasReset(now: now))
        #expect(resetPassed.usedFill(now: now) == nil)
        #expect(resetPassed.usedText(now: now) == "unknown")
        #expect(resetPassed.resetText(now: now, locale: locale, timeZone: zone) == "Reset since this reading")

        let resetExactNow = CompanionHelperQuota.Window(usedPercent: 10, resetsAt: now, limitReached: true)
        #expect(resetExactNow.hasReset(now: now))
        #expect(resetExactNow.usedFill(now: now) == nil)
        #expect(resetExactNow.usedText(now: now) == "unknown")
        #expect(resetExactNow.resetText(now: now, locale: locale, timeZone: zone) == "Reset since this reading")

        let blank = CompanionHelperQuota.Bucket(group: " \n", bucket: "", window: "\t", reading: .init())
        #expect(blank.groupText == "Unknown group" && blank.bucketText == "Unknown bucket" && blank.windowText == "Unknown window")
    }

    @Test func resetTextIncludesDateOnlyWhenMoreThanAWeekAway() {
        let soon = now.addingTimeInterval(2 * CompanionQuotaBar.daySeconds) // Mon Dec 7 12:00 UTC
        let soonText = CompanionHelperQuota.Window(usedPercent: 20, resetsAt: soon).resetText(now: now, locale: locale, timeZone: zone)
        #expect(soonText?.hasPrefix("Resets ") == true)
        #expect(soonText?.contains("Mon") == true)
        #expect(soonText?.contains("Dec") == false)

        let far = now.addingTimeInterval(20 * CompanionQuotaBar.daySeconds) // Fri Dec 25 12:00 UTC
        let farText = CompanionHelperQuota.Window(usedPercent: 20, resetsAt: far).resetText(now: now, locale: locale, timeZone: zone)
        #expect(farText?.hasPrefix("Resets ") == true)
        #expect(farText?.contains("Dec") == true)
        #expect(farText?.contains("25") == true)

        #expect(CompanionHelperQuota.Window(usedPercent: 20, resetsAt: nil).resetText(now: now, locale: locale, timeZone: zone) == nil)
        #expect(CompanionHelperQuota.Window(usedPercent: 20, resetsAt: Date(timeIntervalSince1970: .infinity)).resetText(now: now, locale: locale, timeZone: zone) == nil)
    }

    @Test func asOfTextMatchesDesktopUnits() {
        #expect(CompanionHelperQuota.asOfText(asOf: now.addingTimeInterval(5), now: now) == "as of just now")
        #expect(CompanionHelperQuota.asOfText(asOf: now.addingTimeInterval(-30), now: now) == "as of just now")
        #expect(CompanionHelperQuota.asOfText(asOf: now.addingTimeInterval(-150), now: now) == "as of 2m ago")
        #expect(CompanionHelperQuota.asOfText(asOf: now.addingTimeInterval(-3 * CompanionQuotaBar.hourSeconds), now: now) == "as of 3h ago")
        #expect(CompanionHelperQuota.asOfText(asOf: now.addingTimeInterval(-36 * CompanionQuotaBar.hourSeconds), now: now) == "as of 36h ago")
        #expect(CompanionHelperQuota.asOfText(asOf: now.addingTimeInterval(-3 * CompanionQuotaBar.daySeconds), now: now) == "as of 3d ago")
        #expect(CompanionHelperQuota.asOfText(asOf: nil, now: now) == nil)
    }

    @Test func timestampLineUsesServerClockOnlyAndNeverRendersBothLines() {
        let received = ContinuousClock.Instant.now
        let later = received.advanced(by: .seconds(120))
        let asOf = now.addingTimeInterval(-60)

        // Normal case: receivedAt + serverTime + !showsReadingDate -> single "as of …" line using server clock + elapsed.
        let normal = CompanionHelperQuota.timestampLine(
            asOf: asOf, serverTime: now, receivedAt: received,
            showsReadingDate: false, currentInstant: later, locale: locale, timeZone: zone
        )
        #expect(normal == .asOf("as of 3m ago"))
        #expect(CompanionHelperQuota.serverNow(serverTime: now, receivedAt: received, currentInstant: later) == now.addingTimeInterval(120))

        // serverTime nil: never falls back to phone wall clock; renders only "Read at …".
        let noServerTime = CompanionHelperQuota.timestampLine(
            asOf: asOf, serverTime: nil, receivedAt: received,
            showsReadingDate: false, currentInstant: later, locale: locale, timeZone: zone
        )
        #expect(CompanionHelperQuota.serverNow(serverTime: nil, receivedAt: received, currentInstant: later) == nil)
        if case .readAt(let text) = noServerTime {
            #expect(text.hasPrefix("Read at "))
        } else {
            Issue.record("Expected .readAt when serverTime is nil, got \(String(describing: noServerTime))")
        }

        // showsReadingDate true: renders only "Read at …", even when serverTime and receivedAt are present.
        let readingDate = CompanionHelperQuota.timestampLine(
            asOf: asOf, serverTime: now, receivedAt: received,
            showsReadingDate: true, currentInstant: later, locale: locale, timeZone: zone
        )
        if case .readAt(let text) = readingDate {
            #expect(text.hasPrefix("Read at "))
        } else {
            Issue.record("Expected .readAt when showsReadingDate is true, got \(String(describing: readingDate))")
        }

        // Live reading with no asOf -> .ageUnavailable; historical undated -> nil.
        #expect(CompanionHelperQuota.timestampLine(asOf: nil, serverTime: now, receivedAt: received, showsReadingDate: false, currentInstant: later) == .ageUnavailable)
        #expect(CompanionHelperQuota.timestampLine(asOf: nil, serverTime: nil, receivedAt: nil, showsReadingDate: true, currentInstant: later) == nil)
    }

    @Test func paceElapsedPercentAndVoiceOverMatchDesktop() throws {
        let weeklyReset = now.addingTimeInterval(2 * CompanionQuotaBar.daySeconds)
        let weekly = CompanionQuotaBar(key: "weekly", label: "Weekly", limitName: "weekly limit",
                                       windowDuration: CompanionQuotaBar.weeklyWindowSeconds,
                                       window: .init(usedPercent: 40, resetsAt: weeklyReset))
        let elapsed = try #require(weekly.paceElapsedPercent(now: now))
        #expect(abs(elapsed - (5.0 / 7.0) * 100) < 0.001)
        #expect(weekly.paceNote(now: now) == "Even pace would be 71% used by now")

        let fiveHour = CompanionQuotaBar(key: "fiveHour", label: "5-hour", limitName: "5-hour limit",
                                         windowDuration: CompanionQuotaBar.fiveHourWindowSeconds,
                                         window: .init(usedPercent: 10, resetsAt: now.addingTimeInterval(4 * CompanionQuotaBar.hourSeconds)))
        #expect(abs((try #require(fiveHour.paceElapsedPercent(now: now))) - 20) < 0.001)
        #expect(fiveHour.paceNote(now: now) == "Even pace would be 20% used by now")

        // Unknown duration, missing reset, reset passed, or before window began -> nil.
        #expect(CompanionQuotaBar(key: "x", label: "Other", limitName: "limit", windowDuration: nil, window: .init(usedPercent: 10, resetsAt: weeklyReset)).paceElapsedPercent(now: now) == nil)
        #expect(CompanionQuotaBar(key: "x", label: "Weekly", limitName: "weekly limit", windowDuration: CompanionQuotaBar.weeklyWindowSeconds, window: .init(usedPercent: 10, resetsAt: nil)).paceElapsedPercent(now: now) == nil)
        #expect(weekly.paceElapsedPercent(now: weeklyReset) == nil)
        #expect(fiveHour.paceElapsedPercent(now: now.addingTimeInterval(-2 * CompanionQuotaBar.hourSeconds)) == nil)
    }

    @Test func geminiLeadsEvenWhenReachedAndOtherProvidersKeepStableOrderWithReachedLast() {
        let future = now.addingTimeInterval(2 * CompanionQuotaBar.daySeconds)
        func bar(_ key: String, group: String?, reached: Bool = false, reset: Date? = nil) -> CompanionQuotaBar {
            .init(key: key, label: "Weekly", limitName: "weekly limit", group: group,
                  window: .init(usedPercent: reached ? 100 : 92, resetsAt: reset, limitReached: reached))
        }
        let bars = [
            bar("global", group: nil),
            bar("other", group: "Claude and GPT models", reached: true, reset: future),
            bar("new", group: "Helium Models"),
            bar("gemini", group: "Gemini Models", reached: true, reset: future),
            bar("old", group: "Previous pool", reached: true, reset: now)
        ]
        let anti = CompanionQuotaBar.groupPlanBars(bars, now: now, providerID: "antigravity-cli")
        #expect(anti.ungrouped.map(\.key) == ["global"])
        #expect(anti.groups.map(\.group) == ["Gemini Models", "Helium Models", "Previous pool", "Claude and GPT models"])
        #expect(anti.groups.map(\.tier) == [.primary, .secondary, .secondary, .secondary])

        let other = CompanionQuotaBar.groupPlanBars(bars, now: now, providerID: "claude-code")
        #expect(other.groups.map(\.group) == ["Helium Models", "Previous pool", "Claude and GPT models", "Gemini Models"])
        #expect(other.groups.allSatisfy { $0.tier == .primary })
    }

    @Test func antigravityPoolMatchingUsesNamesMembershipAndFamiliesInOrder() {
        func group(_ name: String, models: [String]? = nil) -> CompanionQuotaBarGroup {
            .init(group: name, bars: [.init(key: name, label: "Weekly", limitName: "weekly limit",
                                            window: .init(models: models))])
        }
        let groups = [
            group("Gemini Models", models: ["unseen-codename", "gemini-4-flash"]),
            group("Claude and GPT models", models: ["Gemini Models", "gemini-4-pro"]),
            group("Helium Models")
        ]
        func match(_ model: String?) -> String? { CompanionQuotaBar.antigravityGroupForModel(model, groups: groups) }
        #expect(match("  GEMINI MODELS  ") == "Gemini Models")
        #expect(match("unseen-codename-high[1m]") == "Gemini Models")
        #expect(match("gemini_4_pro_high") == "Claude and GPT models")
        #expect(match("gemini-next-version") == "Gemini Models")
        #expect(match("antigravity-default") == "Gemini Models")
        #expect(match("helium-42") == "Helium Models")
        #expect(match("o3-mini") == "Claude and GPT models")
        #expect(match("claude-sonnet") == "Claude and GPT models")
        #expect(match("pro") == nil)
        #expect(match("default") == nil)
        #expect(match(nil) == nil)
        #expect(CompanionQuotaBar.antigravityGroupForModel("gemini-4-pro",
            groups: groups + [group("Also reports it", models: ["gemini-4-pro"])]) == nil)

        let structured = CompanionQuotaBar.orderProviderQuotaGroups("antigravity-cli",
            groups: [group("Other models"), group("Public model pool", models: ["gemini-4-pro"])], now: now)
        #expect(structured.map(\.group) == ["Public model pool", "Other models"])
        #expect(structured.map(\.tier) == [.primary, .secondary])
    }

    @Test func severityAndReadOnlyReserveCeilingMatchDesktopThresholds() throws {
        let policyJSON: AnnexJSON = .object(["enabled": .bool(true), "version": .integer(1),
                                             "reserves": .object(["codex-cli": .integer(30), "claude-code": .integer(0)])])
        func routing(policy: AnnexJSON, invalid: Bool = false) throws -> CompanionHelperRouting {
            try CompanionHelperRouting(json: .object([
                "revision": .string("r"), "providers": .object([:]), "labels": .object([:]),
                "autoBudget": .object(["policy": policy, "invalid": .bool(invalid), "editable": .bool(false)])
            ]))
        }
        let policy = try #require(routing(policy: policyJSON).autoBudgetPolicy)
        #expect(policy.ceiling(for: "codex-cli") == 70)
        #expect(policy.ceiling(for: "claude-code") == 100)
        #expect(policy.ceiling(for: "antigravity-cli") == 90)
        #expect(policy.ceiling(for: "copilot-cli") == nil)
        #expect(CompanionAutoBudgetPolicy(enabled: false, reserves: policy.reserves).ceiling(for: "codex-cli") == nil)
        #expect(try routing(policy: .null).autoBudgetPolicy == nil)
        #expect(try routing(policy: policyJSON, invalid: true).autoBudgetPolicy == nil)
        #expect(try CompanionHelperRouting(json: .object([
            "revision": .string("r"), "providers": .object([:]), "labels": .object([:]), "autoBudgetPolicy": policyJSON
        ])).autoBudgetPolicy == nil)
        #expect(CompanionAutoBudgetPolicy(json: .object(["enabled": .bool(true), "version": .integer(1),
            "reserves": .object(["codex-cli": .number(15.5), "claude-code": .integer(10)])])) == nil)
        #expect(CompanionAutoBudgetPolicy(json: nil) == nil)

        typealias Severity = CompanionQuotaBar.Severity
        #expect(Severity(used: 0, reserveCeiling: nil) == .normal)
        #expect(Severity(used: 79, reserveCeiling: nil) == .normal)
        #expect(Severity(used: 80, reserveCeiling: nil) == .warning)
        #expect(Severity(used: 70, reserveCeiling: 70) == .warning)
        #expect(Severity(used: 100, reserveCeiling: 70) == .reached)
    }

    @Test func planBarsOrderAndBucketDeduplicationMatchDesktop() {
        let quota = CompanionHelperQuota(
            state: "known",
            weekly: .init(usedPercent: 40, resetsAt: nil),
            fiveHour: .init(usedPercent: 10, resetsAt: nil, limitReached: true),
            modelWindows: [.init(name: "opus", window: .init(usedPercent: 5, resetsAt: nil))]
        )
        let bars = quota.planBars
        #expect(bars.map(\.label) == ["Weekly", "5-hour", "Weekly, Opus"])
        #expect(bars.map(\.windowDuration) == [CompanionQuotaBar.weeklyWindowSeconds, CompanionQuotaBar.fiveHourWindowSeconds, CompanionQuotaBar.weeklyWindowSeconds])

        let bucketQuota = CompanionHelperQuota(state: "known", buckets: [
            .init(group: "Gemini Models", bucket: "Five Hour Limit", window: "5h", reading: .init(usedPercent: 2)),
            .init(group: "Gemini Models", bucket: "Weekly Limit", window: "weekly", reading: .init(usedPercent: 4)),
            .init(group: "Other Models", bucket: "First", window: "monthly", reading: .init(usedPercent: 25)),
            .init(group: "Other Models", bucket: "Second", window: "monthly", reading: .init(usedPercent: 30)),
        ])
        let bucketBars = bucketQuota.planBars
        #expect(bucketBars.map(\.label) == ["Weekly", "5-hour", "monthly, First", "monthly, Second"])
    }

    @Test func bucketsTakePrecedenceOverDuplicateWeeklyFiveHourAndOtherWindows() throws {
        // Real Antigravity payload shape: same windows reported in weekly/fiveHour/otherWindows AND buckets.
        // Mirrors desktop `quotaBars` (src/shared/quota-pace.ts): when buckets are present, only buckets render.
        let reset = "2026-12-08T12:00:00.000Z"
        let fiveHourReset = "2026-12-05T16:00:00.000Z"
        let raw: AnnexJSON = .object([
            "state": .string("known"),
            "asOf": .string("2026-12-05T12:00:00.000Z"),
            "weekly": .object(["usedPercent": .integer(80), "resetsAt": .string(reset)]),
            "fiveHour": .object(["usedPercent": .integer(10), "resetsAt": .string(fiveHourReset)]),
            "otherWindows": .array([
                .object(["usedPercent": .integer(80), "resetsAt": .string(reset)]),
                .object(["usedPercent": .integer(10), "resetsAt": .string(fiveHourReset)]),
            ]),
            "buckets": .array([
                .object(["group": .string("Gemini Models"), "bucket": .string("Weekly Limit Remaining"), "window": .string("weekly"), "usedPercent": .integer(80), "resetsAt": .string(reset)]),
                .object(["group": .string("Gemini Models"), "bucket": .string("Five Hour Limit Remaining"), "window": .string("5h"), "usedPercent": .integer(10), "resetsAt": .string(fiveHourReset)]),
            ]),
        ])
        let quota = try #require(CompanionHelperQuota(json: raw))
        #expect(quota.weekly?.usedPercent == 80)
        #expect(quota.fiveHour?.usedPercent == 10)
        #expect(quota.otherWindows.count == 2)
        #expect(quota.buckets.count == 2)

        let bars = quota.planBars
        #expect(bars.count == 2, "Duplicate windows in weekly/fiveHour/otherWindows must not render alongside buckets")
        #expect(bars.map(\.label) == ["Weekly", "5-hour"])
        #expect(bars.map { $0.usedText(now: now) } == ["80% used", "10% used"])

        let grouped = quota.groupedPlanBars(now: now)
        #expect(grouped.ungrouped.isEmpty)
        #expect(grouped.groups.first?.group == "Gemini Models")
        #expect(grouped.groups.first?.bars.count == 2)
        #expect(grouped.groups.count == 1)

        // When buckets are absent, otherWindows still render once as "Other limit".
        let otherOnly = CompanionHelperQuota(state: "known", otherWindows: [.init(usedPercent: 25, resetsAt: now.addingTimeInterval(3600))])
        #expect(otherOnly.planBars.map(\.label) == ["Other limit"])
        #expect(otherOnly.planBars.map { $0.usedText(now: now) } == ["25% used"])
    }

    @Test func normalizedISOTimestampsKeepWholeAndFractionalSeconds() throws {
        for (text, interval) in [("2027-01-15T08:00:00Z", 1_800_000_000.0),
                                 ("2027-01-15T08:00:00.000Z", 1_800_000_000.0),
                                 ("2027-01-15T08:00:00.250Z", 1_800_000_000.25)] {
            let raw: AnnexJSON = .object(["state": .string("known"), "asOf": .string(text), "resetsAt": .string(text),
                "buckets": .array([.object(["usedPercent": .integer(4), "resetsAt": .string(text)])])])
            let quota = try #require(CompanionHelperQuota(json: raw))
            let bucket = try #require(quota.buckets.first)
            #expect(quota.asOf == Date(timeIntervalSince1970: interval))
            #expect(quota.resetsAt == Date(timeIntervalSince1970: interval))
            #expect(bucket.reading.resetsAt == Date(timeIntervalSince1970: interval))
        }
    }

    @Test func unreadableResetTypesAndNonfiniteDatesStayUnknown() throws {
        for value: AnnexJSON in [.null, .bool(false), .integer(1_800_000_000_000), .number(.infinity), .object([:]), .string("bad date")] {
            let raw: AnnexJSON = .object(["state": .string("known"), "buckets": .array([
                .object(["usedPercent": .integer(50), "resetsAt": value])
            ])])
            let bucket = try #require(CompanionHelperQuota(json: raw)?.buckets.first)
            #expect(bucket.reading.resetsAt == nil)
            #expect(bucket.usedText(now: now) == "50% used")
            #expect(bucket.resetText(now: now, locale: locale, timeZone: zone) == nil)
        }
        let nonfinite = CompanionHelperQuota.Bucket(reading: .init(resetsAt: Date(timeIntervalSince1970: .infinity)))
        #expect(nonfinite.resetText(now: now, locale: locale, timeZone: zone) == nil)
    }

    @Test func unknownFieldsDuplicateNamesAndSavedDecisionsDoNotLoseBuckets() throws {
        let raw: AnnexJSON = .object(["mode": .string("explicit"), "reason": .string("explicit_provider"),
            "provider": .string("antigravity-cli"), "quota": .object(["antigravity-cli": .object([
                "state": .string("known"), "newField": .object(["anything": .bool(true)]), "buckets": .array([
                    .object(["group": .string("G"), "bucket": .string("Same"), "window": .string("weekly"), "usedPercent": .integer(10), "future": .integer(1)]),
                    .object(["group": .string("G"), "bucket": .string("Same"), "window": .string("daily"), "usedPercent": .null])
                ])
            ])])])
        let decision = try #require(CompanionHelperRoutingDecision(json: raw))
        let buckets = try #require(decision.quota["antigravity-cli"]).buckets
        #expect(buckets.count == 2 && buckets.map(\.bucket) == ["Same", "Same"])
        let first = try #require(buckets.first)
        let second = try #require(buckets.dropFirst().first)
        #expect(first.usedText(now: now) == "10% used")
        #expect(second.usedText(now: now) == "unknown")
    }
}
