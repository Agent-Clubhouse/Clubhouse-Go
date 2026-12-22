import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// Clubhouse #5044/#5056 `projections`: tolerant decoding, the computer's exact wording, its window keys,
/// and its 30-minute currency rule on the computer's clock.
@MainActor struct CompanionQuotaProjectionTests {
    /// 2027-01-14T08:10:00Z on the computer's clock.
    private let serverNow = Date(timeIntervalSince1970: 1_799_914_200)
    private var newestAtMs: Int64 { Int64(serverNow.timeIntervalSince1970 * 1_000) - 10 * 60_000 }

    private func json(_ text: String) throws -> AnnexJSON { try JSONDecoder().decode(AnnexJSON.self, from: Data(text.utf8)) }
    private func page(projections: String?) throws -> CompanionHelperRouting {
        let field = projections.map { #", "projections": \#($0)"# } ?? ""
        return try CompanionHelperRouting(json: json(#"""
        {
          "revision": "r1", "labels": {},
          "providers": {
            "claude-code": {"autoEligible": true, "cells": {}, "quota": {
              "state": "known", "asOf": "2027-01-14T08:05:00.000Z",
              "weekly": {"usedPercent": 41, "resetsAt": "2027-01-18T08:00:00.000Z"},
              "fiveHour": {"usedPercent": null, "resetsAt": "2027-01-14T10:00:00.000Z"},
              "modelWindows": [{"name": "fable", "usedPercent": 90, "resetsAt": "2027-01-18T08:00:00.000Z"}]
            }\#(field)},
            "antigravity-cli": {"autoEligible": false, "cells": {}, "quota": {
              "state": "known", "asOf": "2027-01-14T08:05:00.000Z",
              "buckets": [
                {"group": "Gemini Models", "bucket": "Gemini limit", "window": "weekly", "usedPercent": 4, "resetsAt": "2027-01-15T08:00:00.000Z"},
                {"group": "Gemini Models", "bucket": "Daily limit", "window": "daily", "usedPercent": 25, "resetsAt": "2027-01-15T00:00:00.000Z"}
              ]
            }\#(field)}
          }
        }
        """#))
    }
    private func entry(_ outcome: String, lookback: String = "2h", newestAt: Int64? = nil) -> String {
        #"{"lookback": "\#(lookback)", "newestAt": \#(newestAt ?? newestAtMs), \#(outcome)}"#
    }

    // MARK: Wording (usage-format.ts `projectionText`)

    @Test func wordsEveryOutcomeExactlyAsTheComputer() {
        let at = Date(timeIntervalSince1970: 0)
        func text(_ lookback: CompanionQuotaProjection.Lookback, _ outcome: CompanionQuotaProjection.Outcome) -> String {
            CompanionQuotaProjection(lookback: lookback, newestAt: at, outcome: outcome).text(limitName: "weekly limit")
        }
        #expect(text(.twoHours, .left(percent: 12)) == "At the last 2 hours’ rate, projected ~88% used at reset")
        #expect(text(.day, .left(percent: 0)) == "At the last 24 hours’ rate, projected ~100% used at reset")
        #expect(text(.twoHours, .runsOut(early: 0)) == "At the last 2 hours’ rate, weekly limit reached about when it resets")
        #expect(text(.twoHours, .runsOut(early: 299.999)) == "At the last 2 hours’ rate, weekly limit reached about when it resets")
        #expect(text(.day, .runsOut(early: 300)) == "At the last 24 hours’ rate, weekly limit reached ~5 minutes early")
        #expect(text(.twoHours, .runsOut(early: 2 * 86_400)) == "At the last 2 hours’ rate, weekly limit reached ~2 days early")
    }

    @Test func roundsEarlinessLikeTheComputer() {
        let minute: TimeInterval = 60, hour: TimeInterval = 3_600, day: TimeInterval = 86_400
        #expect(CompanionQuotaProjection.earlyText(5 * minute) == "~5 minutes early")
        #expect(CompanionQuotaProjection.earlyText(7.5 * minute) == "~10 minutes early") // Math.round rounds half up.
        #expect(CompanionQuotaProjection.earlyText(7.4 * minute) == "~5 minutes early")
        #expect(CompanionQuotaProjection.earlyText(89 * minute) == "~90 minutes early")
        #expect(CompanionQuotaProjection.earlyText(90 * minute) == "~2 hours early")
        #expect(CompanionQuotaProjection.earlyText(36 * hour - 1) == "~36 hours early")
        #expect(CompanionQuotaProjection.earlyText(36 * hour) == "~2 days early")
        #expect(CompanionQuotaProjection.earlyText(2.5 * day) == "~3 days early")
    }

    // MARK: Decoding

    @Test func decodesBothOutcomesAndBothLookbacks() throws {
        let map = CompanionQuotaProjection.map(json: try json(#"""
        {"weekly": [\#(entry(#""outcome": "runs_out", "earlyMs": 172800000"#)), \#(entry(#""outcome": "left", "leftPercent": 12"#, lookback: "24h"))]}
        """#))
        let newestAt = Date(timeIntervalSince1970: TimeInterval(newestAtMs) / 1_000)
        #expect(map == ["weekly": [
            .init(lookback: .twoHours, newestAt: newestAt, outcome: .runsOut(early: 172_800)),
            .init(lookback: .day, newestAt: newestAt, outcome: .left(percent: 12)),
        ]])
    }

    @Test func dropsUnknownAndMalformedEntriesWithoutDroppingGoodOnes() throws {
        let good = entry(#""outcome": "left", "leftPercent": 7"#)
        let bad = [
            entry(#""outcome": "surplus", "extraMs": 1"#),
            entry(#""outcome": "left", "leftPercent": 7"#, lookback: "7d"),
            entry(#""outcome": "runs_out""#),
            entry(#""outcome": "runs_out", "earlyMs": -1"#),
            entry(#""outcome": "runs_out", "earlyMs": 1e25"#),
            entry(#""outcome": "runs_out", "earlyMs": 9223372036854775807"#),
            entry(#""outcome": "runs_out", "earlyMs": 315360000001"#),
            entry(#""outcome": "runs_out", "earlyMs": "60000""#),
            entry(#""outcome": "left", "leftPercent": 12.5"#),
            entry(#""outcome": "left", "leftPercent": 101"#),
            entry(#""outcome": "left", "leftPercent": null"#),
            #"{"lookback": "2h", "outcome": "left", "leftPercent": 7}"#,
            #"{"lookback": "2h", "newestAt": "yesterday", "outcome": "left", "leftPercent": 7}"#,
            #"{"lookback": 2, "newestAt": 1, "outcome": "left", "leftPercent": 7}"#,
            #""runs_out""#, "null", "[]", "42",
        ]
        let map = CompanionQuotaProjection.map(json: try json(#"""
        {"weekly": [\#((bad + [good]).joined(separator: ", "))], "fiveHour": [\#(bad.joined(separator: ", "))],
         "model:x": {"lookback": "2h"}, "model:y": "left", "model:z": null, "model:w": []}
        """#))
        #expect(map.keys.sorted() == ["weekly"])
        #expect(map["weekly"]?.map(\.outcome) == [.left(percent: 7)])
        for value: AnnexJSON in [.null, .array([]), .string("x"), .integer(1)] {
            #expect(CompanionQuotaProjection.map(json: value).isEmpty)
        }
        #expect(CompanionQuotaProjection.map(json: nil).isEmpty)
        #expect(CompanionQuotaProjection(json: .number(.nan)) == nil)
        // The ceiling itself is still a projection, and words without trapping.
        let ceiling = try #require(CompanionQuotaProjection(json: try json(entry(#""outcome": "runs_out", "earlyMs": 315360000000"#))))
        #expect(ceiling.text(limitName: "weekly limit") == "At the last 2 hours’ rate, weekly limit reached ~3650 days early")
    }

    @Test func malformedProjectionsNeverCostTheProviderItsQuota() throws {
        let routing = try page(projections: #"{"weekly": "x", "fiveHour": [1, null, {"outcome": "left"}]}"#)
        let quota = try #require(routing.providers["claude-code"]?.quota)
        #expect(quota.projections.isEmpty)
        #expect(quota.weekly?.usedPercent == 41)
        let routing2 = try page(projections: "[]")
        #expect(routing2.providers["claude-code"]?.quota?.weekly?.usedPercent == 41)
    }

    // MARK: Keys and bars

    @Test func absentFieldLeavesEveryBarAsToday() throws {
        let routing = try page(projections: nil)
        for id in ["claude-code", "antigravity-cli"] {
            let quota = try #require(routing.providers[id]?.quota)
            #expect(quota.projections.isEmpty)
            let bars = quota.planBars
            #expect(!bars.isEmpty)
            #expect(bars.allSatisfy { $0.projections.isEmpty && $0.projectionTexts(now: serverNow).isEmpty })
            // Identical to the same reading decoded before projections existed.
            var withoutField = quota
            withoutField.projections = [:]
            #expect(withoutField.planBars == bars)
        }
    }

    @Test func mapsTheComputersWindowKeysOntoTheirBars() throws {
        let runs = entry(#""outcome": "runs_out", "earlyMs": 10800000"#)
        let routing = try page(projections: #"""
        {"weekly": [\#(runs)], "fiveHour": [\#(runs)], "model:fable": [\#(runs)], "model:Fable": [\#(runs)],
         "bucket:Gemini Models|weekly|Gemini limit": [\#(runs)], "bucket:Gemini Models|daily|Daily limit": [\#(runs)]}
        """#)
        let claude = try #require(routing.providers["claude-code"]?.quota).planBars
        let texts = Dictionary(uniqueKeysWithValues: claude.map { ($0.key, $0.projectionTexts(now: serverNow)) })
        #expect(texts["weekly"] == ["At the last 2 hours’ rate, weekly limit reached ~3 hours early"])
        // The 5-hour remaining is unknown, so the computer shows no projection for it either.
        #expect(texts["fiveHour"] == [])
        // Keyed by the reported model name, worded with the capitalised name.
        #expect(texts["model:fable"] == ["At the last 2 hours’ rate, Fable weekly limit reached ~3 hours early"])
        let gemini = try #require(routing.providers["antigravity-cli"]?.quota).planBars
        #expect(gemini.map { $0.projectionTexts(now: serverNow) } == [
            ["At the last 2 hours’ rate, weekly limit reached ~3 hours early"],
            ["At the last 2 hours’ rate, daily limit reached ~3 hours early"],
        ])
    }

    @Test func onlyReadingsWithinThirtyMinutesOfTheComputersClockShow() throws {
        let edge = Int64(serverNow.timeIntervalSince1970 * 1_000) - 30 * 60_000
        let routing = try page(projections: #"""
        {"weekly": [\#(entry(#""outcome": "left", "leftPercent": 9"#, newestAt: edge)),
                    \#(entry(#""outcome": "left", "leftPercent": 8"#, lookback: "24h", newestAt: edge - 1))]}
        """#)
        let weekly = try #require(routing.providers["claude-code"]?.quota?.planBars.first { $0.key == "weekly" })
        #expect(weekly.projections.count == 2)
        #expect(weekly.projectionTexts(now: serverNow) == ["At the last 2 hours’ rate, projected ~91% used at reset"])
        // A phone clock running an hour fast must not hide a current projection: callers pass serverNow.
        #expect(weekly.projectionTexts(now: serverNow.addingTimeInterval(3_600)).isEmpty)
        // The live path's serverNow: the computer's time plus time elapsed on the phone since receipt.
        let receivedAt = ContinuousClock.now
        let live = try #require(CompanionHelperQuota.serverNow(serverTime: serverNow.addingTimeInterval(-60), receivedAt: receivedAt,
                                                               currentInstant: receivedAt.advanced(by: .seconds(60))))
        #expect(weekly.projectionTexts(now: live) == ["At the last 2 hours’ rate, projected ~91% used at reset"])
        #expect(weekly.projectionTexts(now: live.addingTimeInterval(1)).isEmpty)
    }
}
