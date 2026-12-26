import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

struct CompanionUsageSummaryTests {
    @Test func usageSummaryDecodesQuotaHistoryAndSeparateProviderRoles() throws {
        let raw = try JSONDecoder().decode(AnnexJSON.self, from: Data(payload.utf8))
        let summary = try CompanionUsageSummary(json: raw)
        #expect(summary.days == 7 && summary.since == "2026-12-01")
        #expect(!summary.noLines && !summary.linesRecorded)
        #expect(summary.roles.map(\.role) == ["helper", "dispatcher"])
        #expect(summary.otherProviders.map(\.provider) == ["future-cli"])
        #expect(summary.otherProviders.first?.totals.output == 0)

        let ag = try #require(summary.providers.first)
        #expect(ag.id == "antigravity-cli" && ag.quotaKind == .reader)
        #expect(ag.quota?.buckets.first?.models == ["gemini", "new-codename"])
        #expect(ag.windowReadAt?["weekly"] == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(ag.quota?.projections["weekly"]?.first?.outcome == .left(percent: 12))
        #expect(ag.roles?.map(\.role) == ["helper"])
        #expect(ag.roles?.first?.totals.turns == 1)
        #expect(summary.roles.first?.totals.turns == 3)
        #expect(summary.providers[1].roles == [])
        #expect(summary.providers[2].roles == nil)

        let history = try #require(ag.quotaHistory?.first)
        #expect(history.windowKey == "weekly" && history.title == "Gemini Models · Weekly")
        #expect(history.samples.count == 3)
        #expect(history.samples[0].at == 1_800_000_000_000 && history.samples[0].usedPercent == 0)
        #expect(history.samples[0].resetsAt == 1_800_100_000_000 && history.samples[0].limitReached == nil)
        #expect(history.samples[0].activity == .init(fixedActive: 2, helperActive: 0))
        #expect(history.samples[1].usedPercent == 99.75 && history.samples[1].limitReached == true)
        #expect(history.samples[2].resetsAt == nil && history.samples[2].activity == nil)
    }

    @Test func tokenTotalsKeepUnknownAndExplicitZeroDistinct() throws {
        let raw = try JSONDecoder().decode(AnnexJSON.self, from: Data(payload.utf8))
        let summary = try CompanionUsageSummary(json: raw)
        let totals = try #require(summary.providers.first?.usage)
        #expect(totals.input == nil && totals.cachedInput == 0)
        #expect(totals.output == 0 && totals.reasoning == nil)
        #expect(totals.cacheWrite == 10 && totals.uncachedInput == nil)
        #expect(totals.turns == 1 && totals.turnsWithoutUsage == 0 && totals.turnsWithoutId == 1)
        #expect(totals.missing == ["input": 1, "reasoning": 1] && totals.sources == ["provider_turn": 1])
        #expect(totals.summaryText.contains("unknown input (0 cached), 0 output, unknown reasoning"))
        #expect(totals.summaryText.contains("1 turn without an ID may be counted twice"))
        #expect(summary.providers[1].usage == nil && summary.providers[2].usage == nil)
    }

    @Test func tokenSummaryCompactsReportedLargeCounts() throws {
        let raw = try JSONDecoder().decode(AnnexJSON.self, from: Data(payload.utf8))
        let summary = try CompanionUsageSummary(json: raw)
        var usage = try #require(summary.providers.first?.usage)
        usage.input = 1_200_000
        usage.cachedInput = 1_000_000
        usage.output = 40_000
        usage.reasoning = 1_900
        #expect(usage.summaryText.contains("1.2M input (1M cached), 40K output, 1.9K reasoning"))
        usage.output = 12_500
        #expect(usage.summaryText.contains("13K output"))
    }

    @Test func missedQuotaRefreshKeepsOnlyThatProvidersPreviouslyMeasuredLimits() throws {
        let raw = try JSONDecoder().decode(AnnexJSON.self, from: Data(payload.utf8))
        let old = try CompanionUsageSummary(json: raw)
        let oldProvider = try #require(old.providers.first)
        for reason in ["read_failed", "not_read", "stale"] {
            var incoming = old
            incoming.days = 1
            incoming.providers[0].quota = .init(state: "unknown", unknownReason: reason,
                                                asOf: oldProvider.quota?.asOf?.addingTimeInterval(600))
            incoming.providers[0].windowReadAt = nil
            incoming.providers[0].quotaHistory = []
            incoming.providers[0].usage = nil
            incoming.providers[0].roles = []
            incoming.providers[1].quota = .init(state: "known", weekly: .init(usedPercent: 0))
            incoming.roles = []
            let result = incoming.retainingPlanLimits(from: old)
            #expect(result.retainedProviderIDs == ["antigravity-cli"])
            #expect(result.summary.providers[0].quota == oldProvider.quota)
            #expect(result.summary.providers[0].windowReadAt == oldProvider.windowReadAt)
            #expect(result.summary.providers[0].quotaHistory == [])
            #expect(result.summary.providers[0].usage == nil)
            #expect(result.summary.providers[0].roles == [])
            #expect(result.summary.providers[1] == incoming.providers[1])
            #expect(result.summary.roles.isEmpty && result.summary.days == 1)
            #expect(incoming.retainingPlanLimits(from: nil).retainedProviderIDs.isEmpty)
        }
        var unfinished = old
        unfinished.providers[0].quota = nil
        #expect(unfinished.retainingPlanLimits(from: old).summary.providers[0].quota == oldProvider.quota)
    }

    @Test func quotaAnswersReplaceHeldReadingsEvenWhenTheyHaveNoPlanOrExplicitZero() throws {
        let raw = try JSONDecoder().decode(AnnexJSON.self, from: Data(payload.utf8))
        let old = try CompanionUsageSummary(json: raw)
        let answers: [CompanionHelperQuota] = [
            .init(state: "unknown", unknownReason: "not_applicable"),
            .init(state: "unknown", unknownReason: "not_supported"),
            .init(state: "known", weekly: .init(usedPercent: 0)),
            .init(state: "exhausted", weekly: .init(limitReached: true))
        ]
        for answer in answers {
            var incoming = old
            incoming.providers[0].quota = answer
            incoming.providers[0].windowReadAt = nil
            let result = incoming.retainingPlanLimits(from: old)
            #expect(result.retainedProviderIDs.isEmpty)
            #expect(result.summary.providers[0].quota == answer)
            #expect(result.summary.providers[0].windowReadAt == nil)
        }
        var unsupported = old
        unsupported.providers[0].quotaKind = .unknown
        unsupported.providers[0].quota = nil
        let result = unsupported.retainingPlanLimits(from: old)
        #expect(result.retainedProviderIDs.isEmpty && result.summary.providers[0].quota == nil)
    }

    @Test func requiredSummaryKeysAndDaysAreValidated() throws {
        let raw = try JSONDecoder().decode(AnnexJSON.self, from: Data(payload.utf8))
        guard case .object(var fields) = raw else { Issue.record("Expected summary object"); return }
        for value: AnnexJSON in [.number(1.2), .integer(2), .string("7"), .null] {
            fields["days"] = value
            #expect(throws: AnnexTransportError.malformedResponse) { try CompanionUsageSummary(json: .object(fields)) }
        }
        fields["days"] = .integer(1)
        fields["noLines"] = .bool(true)
        fields["linesRecorded"] = .bool(false)
        let empty = try CompanionUsageSummary(json: .object(fields))
        #expect(empty.noLines && !empty.linesRecorded)
        fields["linesRecorded"] = nil
        #expect(throws: AnnexTransportError.malformedResponse) { try CompanionUsageSummary(json: .object(fields)) }
    }

    @Test func burnHistorySplitsResetEpochsAndRetainsLimitAndUnknownResetData() throws {
        let base = 1_800_000_000_000.0
        let hour = 3_600_000.0
        func sample(_ offset: Double, _ used: Double, _ reset: Double?, reached: Bool? = nil) -> CompanionQuotaHistorySampleV2 {
            .init(at: base + offset * hour, usedPercent: used,
                  resetsAt: reset.map { base + $0 * hour }, limitReached: reached)
        }
        let history = CompanionUsageBurnHistory(samples: [
            sample(6, 8, nil), sample(0, 20, 2), sample(1, 100, 2.03, reached: true),
            sample(3, 3, 5), sample(4, 49, 5), sample(7, 9, nil)
        ])
        #expect(history.segments.map { $0.map(\.usedPercent) } == [[20, 100], [3, 49], [8, 9]])
        #expect(history.resetMarkers.map(\.timeIntervalSince1970) == [(base + 2.03 * hour) / 1000, (base + 5 * hour) / 1000])
        #expect(history.segments.first?.last?.limitReached == true)
        let unknownToTimed = CompanionUsageBurnHistory(samples: [sample(0, 20, nil), sample(1, 10, 3)])
        #expect(unknownToTimed.segments.map(\.count) == [1, 1])
        #expect(unknownToTimed.resetMarkers.first?.timeIntervalSince1970 == (base + hour) / 1000)
    }

    @Test func tiedReadingsKeepTheirOrderAndCompareResetsWithTheirImmediateNeighbor() {
        let history = CompanionUsageBurnHistory(samples: [
            .init(at: 2, usedPercent: 10, resetsAt: 1_000_000),
            .init(at: 1, usedPercent: 80, resetsAt: .nan),
            .init(at: 2, usedPercent: 30, resetsAt: 1_300_000),
            .init(at: 2, usedPercent: 20, resetsAt: 1_600_000)
        ])
        #expect(history.segments.map { $0.map(\.usedPercent) } == [[80], [10, 30, 20]])
        #expect(history.resetMarkers == [Date(timeIntervalSince1970: 0.002)])
    }

    @Test func burnHistoryFiltersNonfinitePointsAndBoundsTheWindow() {
        let latest = 1_800_000_000_000.0
        let span = CompanionUsageBurnHistory.duration * 1_000
        let history = CompanionUsageBurnHistory(samples: [
            .init(at: latest, usedPercent: 140, resetsAt: .infinity),
            .init(at: .nan, usedPercent: 20), .init(at: .infinity, usedPercent: 4),
            .init(at: -1, usedPercent: 20), .init(at: 1e300, usedPercent: 20),
            .init(at: latest, usedPercent: .infinity), .init(at: latest, usedPercent: .nan),
            .init(at: latest - span - 1, usedPercent: 33),
            .init(at: latest - span, usedPercent: -3), .init(at: latest - 1_000, usedPercent: 14)
        ])
        #expect(history.segments.map { $0.map(\.usedPercent) } == [[0, 14, 100]])
        #expect(history.points.first?.at.timeIntervalSince1970 == (latest - span) / 1000)
        #expect(history.resetMarkers.isEmpty)
        #expect(CompanionUsageBurnHistory(samples: [.init(at: 0, usedPercent: 30)]).points.count == 1)
        #expect(CompanionUsageBurnHistory(samples: []).points.isEmpty)
    }

    @MainActor @Test func previewHasTwoPeriodsRealZeroesAndBurnHistory() async throws {
        let service = CompanionPreviewService()
        let daily = try #require(try await service.usageSummary(hostID: CompanionPreviewService.target.hostID, days: 1, refreshQuota: false))
        let weekly = try #require(try await service.usageSummary(hostID: CompanionPreviewService.target.hostID, days: 7, refreshQuota: true))
        #expect(daily.since > weekly.since)
        #expect(daily.roles.map(\.role) == ["dispatcher", "orchestrator", "helper"])
        let codex = try #require(weekly.providers.first { $0.id == "codex-cli" })
        #expect(codex.usage?.cachedInput == 0)
        #expect(codex.roles?.map(\.role) == ["dispatcher"])
        #expect(codex.usage?.turns == 15)
        let ag = try #require(weekly.providers.first { $0.id == "antigravity-cli" })
        let series = try #require(ag.quotaHistory)
        #expect(series.count >= 2)
        #expect(series.contains { !CompanionUsageBurnHistory(samples: $0.samples).resetMarkers.isEmpty })
        #expect(ag.usage == nil && ag.roles == [])
    }

    private let payload = #"""
    {
      "days": 7, "since": "2026-12-01", "noLines": false, "linesRecorded": false,
      "providers": [
        {
          "id": "antigravity-cli", "name": "Antigravity CLI", "quotaKind": "reader",
          "quota": {"state": "known", "source": "cli_query", "asOf": "2027-01-15T08:00:00.000Z",
            "buckets": [{"group": "Gemini Models", "bucket": "Weekly", "window": "weekly",
              "usedPercent": 4, "resetsAt": null, "models": ["gemini", "new-codename"]}]},
          "windowReadAt": {"weekly": "2027-01-15T08:00:00Z"},
          "projections": {"weekly": [{"lookback": "2h", "newestAt": 1800000000000, "outcome": "left", "leftPercent": 12}]},
          "quotaHistory": [{"windowKey": "weekly", "label": "Weekly", "group": "Gemini Models", "samples": [
            {"at": 1800000000000, "usedPercent": 0, "resetsAt": 1800100000000, "activity": {"fixedActive": 2, "helperActive": 0}},
            {"at": 1800000001000, "usedPercent": 99.75, "resetsAt": 1800100000000, "limitReached": true},
            {"at": 1800100100000, "usedPercent": 2, "resetsAt": null},
            {"at": -1, "usedPercent": 30}, {"at": "1800000000000", "usedPercent": 50},
            {"at": 1800000000000, "usedPercent": null}, {"at": 1800000000000, "usedPercent": "8"}
          ]}],
          "usage": {"turns": 1, "turnsWithoutUsage": 0, "turnsWithoutId": 1,
            "input": null, "cachedInput": 0, "cacheWrite": 10, "output": 0, "reasoning": null, "uncachedInput": null,
            "missing": {"input": 1, "reasoning": 1}, "sources": {"provider_turn": 1}},
          "roles": [{"role": "helper", "turns": 1, "turnsWithoutUsage": 0, "turnsWithoutId": 1}]
        },
        {"id": "claude-code", "name": "Claude Code", "quotaKind": "reader", "roles": [], "usage": null},
        {"id": "copilot-cli", "name": "Copilot", "quotaKind": "unknown"}
      ],
      "roles": [
        {"role": "helper", "turns": 3, "turnsWithoutUsage": 2, "turnsWithoutId": 1},
        {"role": "dispatcher", "turns": 2, "turnsWithoutUsage": 0, "turnsWithoutId": 0, "output": 900}
      ],
      "otherProviders": [{"provider": "future-cli", "turns": 1, "turnsWithoutUsage": 0, "turnsWithoutId": 0, "output": 0}]
    }
    """#
}
