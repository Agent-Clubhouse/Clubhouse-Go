import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport
@testable import CompanionDomain

/// Wave 1 binding for Domain 05 (`helper-presets-and-requests.feature`, `helper-auto-rules.feature`).
/// Fixture: `specs/fixtures/helper-presets-and-auto-rules.json` (verbatim from Desktop `origin/main`).
///
/// Desktop owns request resolution, preset fallback evaluation, scheduled Auto rule timelines, and
/// rule-priority selection. Go is a read-only viewer of the host's reported routing state, cells,
/// decisions, labels, and effective Auto status, plus consumed tombstones for answered/refused requests.
@Suite struct BehaviorSpec05HelperPresetsTests {
    private static let fixtureName = "helper-presets-and-auto-rules.json"

    @Test func helperRequestDecisionsDecodeAndPreserveHostExplanationCodes() throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let requests = try #require(BehaviorSpecFixtures.array(fixture["requests"]))
        #expect(requests.count == 6)

        let labels: CompanionHelperRouting.Labels = [
            "reason": [
                "explicit_request": "Requested explicitly",
                "preset_on_cli": "Using preset"
            ]
        ]

        var decodedCount = 0
        var refusalCount = 0

        for entry in requests {
            let expected = try #require(entry["expected"])
            let inputs = try #require(entry["inputs"])
            let request = try #require(inputs["request"])

            if let refusalCode = expected["code"]?.string {
                // Desktop-host-enforced refusal when neither saved nor built-in preset is valid at approval.
                #expect(refusalCode == "no_valid_mapping")
                refusalCount += 1

                // Go-observable counterpart: once refused/answered, the request is tombstoned and disappears
                // from the waiting list until its retention window expires.
                var consumed = CompanionConsumedHelperRequests()
                let held = CompanionHelperRequest(
                    id: "req-no-valid-mapping",
                    hostID: "host-a",
                    projectID: "proj-a",
                    kind: .start,
                    requesterID: "orch-1",
                    requesterName: "Orchestrator",
                    helperID: nil,
                    helperName: "Helper",
                    requestedAt: Date(timeIntervalSince1970: 1_767_605_400),
                    expiresAt: nil,
                    summary: "Start Hard helper",
                    task: "Investigate",
                    requestedRouting: .init(
                        provider: request["orchestratorCli"]?.string,
                        model: request["model"]?.string,
                        effort: request["effort"]?.string,
                        difficulty: request["difficulty"]?.string
                    )
                )
                consumed.record(held, at: Date(timeIntervalSince1970: 1_767_605_400))
                #expect(consumed.contains(held, at: Date(timeIntervalSince1970: 1_767_605_401)))
                continue
            }

            let provider = try #require(expected["provider"]?.string)
            let mode = try #require(expected["mode"]?.string)
            let reason = try #require(expected["reason"]?.string)
            let modelSource = try #require(expected["modelSource"]?.string)
            let fallback = try #require(expected["fallback"]?.string)

            var resolved: [String: AnnexJSON] = ["provider": .string(provider)]
            if let model = expected["model"]?.string { resolved["model"] = .string(model) }
            if let effort = expected["effort"]?.string { resolved["effort"] = .string(effort) }
            if let difficulty = request["difficulty"]?.string { resolved["difficulty"] = .string(difficulty) }

            var payload: [String: AnnexJSON] = [
                "mode": .string(mode),
                "reason": .string(reason),
                "resolved": .object(resolved)
            ]
            if fallback != "none" { payload["fallback"] = .string(fallback) }

            let decision = try #require(CompanionHelperRoutingDecision(json: .object(payload)))
            #expect(decision.mode == mode)
            #expect(decision.reason == reason)
            #expect(decision.selection.provider == provider)
            #expect(decision.selection.model == expected["model"]?.string)
            #expect(decision.selection.effort == expected["effort"]?.string)
            #expect(decision.fallback == (fallback == "none" ? nil : fallback))
            #expect(!decision.reasonText(labels: labels).isEmpty)
            #expect(decision.reasonText(labels: labels) == labels["reason"]?[reason])

            // Verify cell decoding reflects saved vs built-in preset fallback visibility.
            if let difficulty = request["difficulty"]?.string {
                let effective: AnnexJSON = expected["model"]?.string.map { model in
                    var obj: [String: AnnexJSON] = ["model": .string(model)]
                    if let effort = expected["effort"]?.string { obj["effort"] = .string(effort) }
                    return .object(obj)
                } ?? .null
                let saved = inputs["saved"]
                let custom: AnnexJSON = saved?.string == nil && saved?["model"]?.string != nil ? .object([
                    "model": saved!["model"]!,
                    "effort": saved?["effort"] ?? .null
                ]) : .null
                var cell: [String: AnnexJSON] = [
                    "source": .string(modelSource),
                    "state": .string(fallback == "builtin_preset" ? "stale" : "ok"),
                    "editable": .bool(true),
                    "effective": effective
                ]
                if custom != .null { cell["custom"] = custom }
                if fallback != "none" { cell["fallback"] = .string(fallback) }

                let routing = try CompanionHelperRouting(json: .object([
                    "revision": .string("rev-05"),
                    "labels": .object(["reason": .object(labels["reason"]!.mapValues(AnnexJSON.string))]),
                    "providers": .object([
                        provider: .object([
                            "autoEligible": .bool(true),
                            "cells": .object([difficulty: .object(cell)])
                        ])
                    ])
                ]))
                let decodedCell = try #require(routing.providers[provider]?.cells[difficulty])
                #expect(decodedCell.source == modelSource)
                #expect(decodedCell.fallback == (fallback == "none" ? nil : fallback))
                if fallback == "builtin_preset" {
                    // Saved choice remains visible to review or reset even when built-in fallback applies.
                    #expect(decodedCell.custom?.model == saved?["model"]?.string)
                    #expect(decodedCell.effective?.model == expected["model"]?.string)
                    #expect(decodedCell.choiceSource == "Custom")
                }
            }
            decodedCount += 1
        }

        #expect(decodedCount == 5)
        #expect(refusalCount == 1)
    }

    @Test func scheduledSelectionOutcomesDecodeAsGoDecisions() throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let ruleTimeline = try #require(BehaviorSpecFixtures.array(fixture["ruleTimeline"]))
        #expect(ruleTimeline.count == 1)
        // Rule scheduling/expiry evaluation is Desktop-host-only; Go displays host-reported Auto policy and decisions.
        let statuses = try #require(BehaviorSpecFixtures.stringArray(ruleTimeline[0]["expected"]?["statuses"]))
        #expect(statuses == ["Scheduled", "Active", "Expired"])

        let scheduled = try #require(BehaviorSpecFixtures.array(fixture["scheduledSelection"]))
        #expect(scheduled.count == 4)

        for entry in scheduled {
            let expected = try #require(entry["expected"])
            let provider = try #require(expected["provider"]?.string)
            let reason = try #require(expected["reason"]?.string)

            let decision = try #require(CompanionHelperRoutingDecision(json: .object([
                "mode": .string("auto"),
                "reason": .string(reason),
                "resolved": .object(["provider": .string(provider)])
            ])))
            #expect(decision.mode == "auto")
            #expect(decision.selection.provider == provider)
            #expect(decision.reason == reason)
            #expect(decision.reasonText(labels: ["reason": [reason: reason]]) == reason)
        }
    }

    @Test func projectOffOverridesComputerAutoSetting() throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let autoStatus = try #require(BehaviorSpecFixtures.array(fixture["autoStatus"])?.first)
        let inputs = try #require(autoStatus["inputs"])
        let expected = try #require(autoStatus["expected"])

        let appEnabled = try #require(inputs["app"]?.boolOrNil as Bool?)
        let projectOff = try #require(inputs["projectOff"]?.boolOrNil as Bool?)
        let effective = try #require(expected["effective"]?.boolOrNil as Bool?)
        let reason = try #require(expected["reason"]?.string)
        let source = try #require(expected["source"]?.string)
        let label = try #require(expected["label"]?.string)

        let autoJSON: AnnexJSON = .object([
            "effective": .bool(effective),
            "source": .string(source),
            "reason": .string(reason),
            "scopes": .object([
                "app": .object([
                    "value": .bool(appEnabled),
                    "editable": .bool(true),
                    "choices": .array([.bool(true), .bool(false)])
                ]),
                "project": .object([
                    "value": .string(projectOff ? "off" : "inherit"),
                    "editable": .bool(true),
                    "choices": .array([.string("off"), .null])
                ])
            ])
        ])

        let decoded = try #require(CompanionHelperAuto(json: autoJSON))
        #expect(decoded.effective == false)
        #expect(decoded.source == "project")
        #expect(decoded.reason == "project_off")
        #expect(decoded.scopes["app"]?.value == .enabled(true))
        #expect(decoded.scopes["project"]?.value == .off)
        #expect(decoded.reasonText(labels: ["autoOff": [reason: label]]) == label)
    }
}
