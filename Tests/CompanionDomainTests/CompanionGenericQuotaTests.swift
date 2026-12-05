import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@MainActor struct CompanionGenericQuotaTests {
    private let locale = Locale(identifier: "en_US_POSIX")
    private let zone = TimeZone(secondsFromGMT: 0)!

    @Test func antigravityWithoutPresetsAndFutureCLIKeepEveryGroupAndWindow() throws {
        let page = try CompanionPreviewService.genericQuotaPage()
        let provider = try #require(page.providers["antigravity-cli"])
        #expect(provider.cells.isEmpty && !provider.autoEligible)
        let quota = try #require(provider.quota)
        #expect(quota.buckets.count == 4)
        #expect(quota.bucketGroups.map(\.name) == ["Gemini Models", "Other Models"])
        #expect(quota.bucketGroups.map { $0.buckets.count } == [3, 1])
        #expect(quota.buckets.map(\.window) == ["weekly", "daily", "hourly", "rolling_moon"])
        #expect(quota.buckets.first?.reading.usedPercent == 4)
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
            #expect(b.remainingText(locale: locale) == "Unknown")
            #expect(b.resetText(locale: locale, timeZone: zone) == "Reset time unknown")
        }
        let q = try #require(CompanionHelperQuota(json: .object(["state": .string("known"), "buckets": .array([
            .object([:]), .null, .object(["group": .null, "bucket": .null, "window": .null, "usedPercent": .null, "resetsAt": .null])
        ])])))
        #expect(q.buckets.count == 3)
        #expect(q.bucketGroups.count == 1)
        for b in q.buckets {
            #expect(b.groupText == "Unknown group" && b.bucketText == "Unknown bucket" && b.windowText == "Unknown window")
            #expect(b.remainingText(locale: locale) == "Unknown")
        }
        for buckets: AnnexJSON? in [nil, .null, .string("unreadable")] {
            var raw: [String: AnnexJSON] = ["state": .string("unknown")]
            raw["buckets"] = buckets
            let missing = try #require(CompanionHelperQuota(json: .object(raw)))
            #expect(missing.buckets.isEmpty && missing.bucketGroups.isEmpty)
        }
    }

    @Test func onlyReportedPercentagesProduceRemainingAndResetFormatting() {
        for (used, expected): (Double?, String) in [(nil, "Unknown"), (0, "100% remaining"), (100, "0% remaining"), (12.5, "87.5% remaining")] {
            let b = CompanionHelperQuota.Bucket(group: "Group", bucket: "Bucket", window: "weekly",
                reading: .init(usedPercent: used, resetsAt: Date(timeIntervalSince1970: 1_800_000_000)))
            #expect(b.remainingText(locale: locale) == expected)
            #expect(b.resetText(locale: locale, timeZone: zone).replacingOccurrences(of: "\u{202F}", with: " ") == "Resets Jan 15, 2027 at 8:00 AM")
        }
        for used in [-1.0, 101, .infinity, .nan] {
            let invalid = CompanionHelperQuota.Bucket(reading: .init(usedPercent: used))
            #expect(invalid.remainingPercent == nil && invalid.remainingText(locale: locale) == "Unknown")
        }
        let blank = CompanionHelperQuota.Bucket(group: " \n", bucket: "", window: "\t", reading: .init())
        #expect(blank.groupText == "Unknown group" && blank.bucketText == "Unknown bucket" && blank.windowText == "Unknown window")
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
            #expect(bucket.remainingText(locale: locale) == "50% remaining")
            #expect(bucket.resetText(locale: locale, timeZone: zone) == "Reset time unknown")
        }
        let nonfinite = CompanionHelperQuota.Bucket(reading: .init(resetsAt: Date(timeIntervalSince1970: .infinity)))
        #expect(nonfinite.resetText(locale: locale, timeZone: zone) == "Reset time unknown")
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
        #expect(first.remainingText(locale: locale) == "90% remaining")
        #expect(second.remainingText(locale: locale) == "Unknown")
    }
}
