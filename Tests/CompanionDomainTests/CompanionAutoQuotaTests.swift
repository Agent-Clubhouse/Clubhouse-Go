import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// Later than any run: the fixtures' held start expires 2027-01-16, and these tests answer it on the wall clock (#1280).
private let unexpired = "2099-01-01T00:00:00.000Z"

/// Locked desktop contract; no provider, account or real Auto start is exercised.
@MainActor @Suite struct CompanionAutoQuotaTests {
    @Test func autoScopesPreserveEffectiveOutcomeAndDesktopWords() throws {
        let fixture = try ContractFixtures.json("helper-routing-auto.json")
        guard case .object(let cases)? = fixture["cases"] else { Issue.record("Missing Auto cases"); return }
        let labels = try CompanionHelperRouting(json: ContractFixtures.json("helper-routing.json")["bare"]!["response"]!["body"]!).labels
        for (_, value) in cases {
            let auto = try #require(CompanionHelperAuto(json: value))
            #expect(auto.effective == value["effective"]?.boolOrNil)
            #expect(auto.source == value["source"]?.string && auto.reason == value["reason"]?.string)
            if !auto.effective { #expect(auto.reasonText(labels: labels) != nil) }
        }
        let dispatcher = try #require(CompanionHelperAuto(json: cases["dispatcherLocked"]))
        #expect(dispatcher.scopes.values.allSatisfy { !$0.editable })
        let notOrchestrating = try #require(CompanionHelperAuto(json: cases["notOrchestrating"]))
        #expect(notOrchestrating.scopes["agent"]?.editable == true && !notOrchestrating.effective)
        // Personas were retired (Clubhouse #2901): the scope stays on the wire, never set and never editable.
        #expect(notOrchestrating.scopes["persona"] == .init(value: .inherit, editable: false, choices: []))
        #expect(cases["mcpOff"] == nil && labels["autoOff"]?["persona_off"] == nil, "Neither is sent any more")
        // An own true value must not override the desktop's effective false result (`decideHelperAuto`).
        let contradictory: AnnexJSON = .object(["effective": .bool(false), "source": .string("agent"), "reason": .string("orchestration_off"),
            "scopes": .object(["agent": .object(["value": .bool(true), "editable": .bool(true)])])])
        let blocked = try #require(CompanionHelperAuto(json: contradictory))
        #expect(!blocked.effective && blocked.scopes["agent"]?.value == .enabled(true))
        #expect(blocked.reasonText(labels: labels) == labels["autoOff"]?["orchestration_off"])
    }

    @Test func quotaStatesAndPollingFollowCommittedMixedAndMissingTTLs() throws {
        let fixture = try ContractFixtures.json("helper-routing-quota.json")
        guard case .object(let cases)? = fixture["cases"], case .object(let full)? = fixture["fullResponses"] else { Issue.record("Missing quota fixtures"); return }
        for (_, value) in cases {
            let quota = try #require(CompanionHelperQuota(json: value))
            #expect(quota.state == value["state"]?.string && quota.unknownReason == value["unknownReason"]?.string)
            #expect(quota.modelWindows.map(\.name) == value["modelWindows"].arrayValue.compactMap { $0["name"]?.string })
        }
        let exhausted = try #require(CompanionHelperQuota(json: cases["exhausted"]))
        #expect(exhausted.weekly?.limitReached == true && exhausted.weekly?.usedPercent == 96)
        #expect(exhausted.fiveHour?.limitReached == nil, "Older windows do not report the optional reached-limit flag")
        for (_, item) in full {
            let raw = try #require(item["response"])
            let quotas = raw["providers"].map { value -> [CompanionHelperQuota] in
                guard case .object(let providers) = value else { return [] }
                return providers.values.compactMap { .init(json: $0["quota"]) }
            } ?? []
            #expect(CompanionHelperQuota.nextRefreshDelay(quotas) == item["nextFetchSeconds"]?.integer.map(Double.init))
        }
        #expect(CompanionHelperQuota.nextRefreshDelay([.init(state: "unknown", refreshAfterSeconds: 0)]) == 5)
        #expect(CompanionHelperQuota.nextRefreshDelay([.init(state: "unknown", refreshAfterSeconds: 1e21)]) == 86_400)
        #expect(CompanionHelperQuota.nextRefreshDelay([.init(state: "unknown")]) == nil)
        #expect(CompanionHelperQuota.nextRefreshDelay([.init(state: "unknown", refreshAfterSeconds: -1)]) == nil)
        let old = Date(timeIntervalSince1970: 10), server = Date(timeIntervalSince1970: 70)
        #expect(CompanionHelperQuota.age(asOf: old, serverTime: server, elapsed: .seconds(30)) == 90)
        #expect(CompanionHelperQuota.age(asOf: nil, serverTime: server, elapsed: .seconds(30)) == nil)
    }

    @Test func warningsAndSavedDecisionsKeepHistoryAndUnknownCodesReadable() throws {
        let fixture = try ContractFixtures.json("helper-routing-auto.json")
        let held = try #require(fixture["heldStartWithWarning"])
        let requests = CompanionLiveService.helperRequests(from: .array([held]), hostID: "h")
        #expect(requests.first?.startWarning?.message == held["startWarning"]?["message"]?.string)
        let routing = try #require(CompanionHelperRoutingDecision(json: fixture["settingsRouting"]?["explicitWithWarning"]))
        #expect(routing.warning?.message == routing.displayWarning)
        #expect(routing.warning?.asOf != nil && routing.decidedAt != nil)
        let unknown = try #require(CompanionHelperStartWarning(json: .object(["code": .string("future_code"), "asOf": .null, "message": .string("Desktop warning.")])))
        #expect(unknown.message == "Desktop warning." && unknown.asOf == nil)
        let unknownQuota = try #require(CompanionHelperRoutingDecision(json: fixture["settingsRouting"]?["unknownQuota"]))
        #expect(unknownQuota.quota["codex-cli"]?.state == "unknown")
        #expect(unknownQuota.quota["codex-cli"]?.unknownReason == "not_applicable")
    }

    @Test func ownAutoFieldAndEffectiveFieldStayIndependentAndClearIsExplicit() throws {
        for item in try ContractFixtures.cases("commands/agent.update.json") {
            guard let raw = item["request"]?["orchestration"]?["autoHelpers"], let result = item["response"]?["body"]?["result"] else { continue }
            let settings = try CompanionAgentSettings(json: result)
            #expect(settings.orchestration?.autoHelpers == result["orchestration"]?["autoHelpers"]?.boolOrNil)
            #expect(settings.orchestration?.autoHelpersEffective == result["orchestration"]?["autoHelpersEffective"]?.boolOrNil)
            let change = CompanionSettingsChange(orchestration: .init(autoHelpers: raw.boolOrNil.map { .set($0) } ?? .clear))
            let command = AnnexCommand(commandID: try #require(item["request"]?["commandId"]?.string), epoch: try #require(item["request"]?["epoch"]?.string),
                kind: .update(.init(agentID: try #require(item["request"]?["agentId"]?.string), change: change)))
            #expect(try JSONDecoder().decode(AnnexJSON.self, from: command.encoded()) == item["request"])
        }
    }

    @Test func definiteAutoRefusalsConsumeAndWarnedApprovalRemainsSuccessful() async throws {
        let caps = try ContractFixtures.body("capabilities.json")
        let page = try #require(ContractFixtures.json("helper-routing.json")["bare"]?["response"]?["body"])
        let cases = try ContractFixtures.cases("commands/helper.approve.json")
        for name in ["auto_off", "no_candidate", "accepted start, with a warning"] {
            let item = try #require(cases.first { $0["name"]?.string == name })
            let receipt = try #require(item["response"]?["body"]).decode(AnnexCommandReceipt.self)
            let h = try await LiveServiceHarness.start { transport in
                await transport.setEpoch(caps["epoch"]?.string ?? "")
                await transport.setCommands(caps["commands"].arrayValue.compactMap(\.string))
                await transport.setFeature("helperRouting", caps["helperRouting"] ?? .null)
                await transport.setFeature("helperRequests", caps["helperRequests"] ?? .null)
                await transport.setRead("helperRouting", page)
            }
            defer { h.stop() }
            let fixture = try ContractFixtures.json("helper-routing-auto.json")
            guard case .object(var held) = try #require(fixture["heldStart"]) else { Issue.record("Missing held start"); return }
            held["requestId"] = item["request"]?["requestId"]
            held["expiresAt"] = .string(unexpired)
            await h.transport.emit(h.snapshotEvent(["helperRequests": .array([.object(held)])]))
            try await h.waitUntil { h.host?.helperRequests.count == 1 }
            let request = try #require(h.host?.helperRequests.first)
            await h.transport.enqueue(.receipt(receipt))
            await h.store.answer(request, approve: true)
            if receipt.status == .rejected { #expect(h.store.notices[.helperRequestRefused] == receipt.error?.message) }
            else { try await h.waitUntil { h.store.notices.notice(.helperStartWarning)?.helperStartWarning?.message == receipt.result?["warning"]?["message"]?.string } }
            #expect(!h.store.canAnswer(request))
            await h.store.answer(request, approve: true)
            #expect(await h.transport.executed.count == 1)
        }
    }

    @Test func staleHostSnapshotAfterWarnedApprovalCannotReenableOrDuplicate() async throws {
        let caps = try ContractFixtures.body("capabilities.json")
        let page = try #require(ContractFixtures.json("helper-routing.json")["bare"]?["response"]?["body"])
        let cases = try ContractFixtures.cases("commands/helper.approve.json")
        let item = try #require(cases.first { $0["name"]?.string == "accepted start, with a warning" })
        let receipt = try #require(item["response"]?["body"]).decode(AnnexCommandReceipt.self)
        let h = try await LiveServiceHarness.start { transport in
            await transport.setEpoch(caps["epoch"]?.string ?? "")
            await transport.setCommands(caps["commands"].arrayValue.compactMap(\.string))
            await transport.setFeature("helperRouting", caps["helperRouting"] ?? .null)
            await transport.setFeature("helperRequests", caps["helperRequests"] ?? .null)
            await transport.setRead("helperRouting", page)
        }
        defer { h.stop() }
        let fixture = try ContractFixtures.json("helper-routing-auto.json")
        guard case .object(var held) = try #require(fixture["heldStart"]) else { Issue.record("Missing held start"); return }
        held["requestId"] = item["request"]?["requestId"]
        held["expiresAt"] = .string(unexpired)
        await h.transport.emit(h.snapshotEvent(["helperRequests": .array([.object(held)])]))
        try await h.waitUntil { h.host?.helperRequests.count == 1 }
        let staleHosts = h.store.hosts
        let request = try #require(h.host?.helperRequests.first)

        await h.transport.enqueue(.receipt(receipt))
        await h.store.answer(request, approve: true)
        // Replay both a stale store host report (as buffered in the event stream) and a stale desktop snapshot.
        h.store.apply(.hosts(staleHosts))
        await h.transport.emit(h.snapshotEvent(["helperRequests": .array([.object(held)])]))
        try await h.waitUntil {
            h.store.notices.notice(.helperStartWarning)?.helperStartWarning?.message == receipt.result?["warning"]?["message"]?.string
        }
        #expect(!h.store.canAnswer(request))
        #expect(h.host?.helperRequests.isEmpty == true)
        await h.store.answer(request, approve: true)
        #expect(await h.transport.executed.count == 1)
    }

    @Test func failedAcceptLeavesHelperRequestAnswerableExactlyOnceMore() async throws {
        let caps = try ContractFixtures.body("capabilities.json")
        let page = try #require(ContractFixtures.json("helper-routing.json")["bare"]?["response"]?["body"])
        let cases = try ContractFixtures.cases("commands/helper.approve.json")
        let item = try #require(cases.first { $0["name"]?.string == "accepted start, with a warning" })
        let receipt = try #require(item["response"]?["body"]).decode(AnnexCommandReceipt.self)
        let h = try await LiveServiceHarness.start { transport in
            await transport.setEpoch(caps["epoch"]?.string ?? "")
            await transport.setCommands(caps["commands"].arrayValue.compactMap(\.string))
            await transport.setFeature("helperRouting", caps["helperRouting"] ?? .null)
            await transport.setFeature("helperRequests", caps["helperRequests"] ?? .null)
            await transport.setRead("helperRouting", page)
        }
        defer { h.stop() }
        let fixture = try ContractFixtures.json("helper-routing-auto.json")
        guard case .object(var held) = try #require(fixture["heldStart"]) else { Issue.record("Missing held start"); return }
        held["requestId"] = item["request"]?["requestId"]
        held["expiresAt"] = .string(unexpired)
        await h.transport.emit(h.snapshotEvent(["helperRequests": .array([.object(held)])]))
        try await h.waitUntil { h.host?.helperRequests.count == 1 }
        let request = try #require(h.host?.helperRequests.first)

        // 1. Transport error must not consume the request.
        await h.transport.enqueue(.thrown(.disconnected))
        await h.store.answer(request, approve: true)
        #expect(h.store.canAnswer(request))
        #expect(h.host?.helperRequests.count == 1)
        #expect(h.store.notices[.helperAnswer(slot: request.slot)] != nil)

        // 2. Non-consuming refusal must also leave the request answerable.
        await h.transport.enqueue(.rejected(code: "not_running", message: "Wake the agent before approving."))
        await h.store.answer(request, approve: true)
        #expect(h.store.canAnswer(request))
        #expect(h.host?.helperRequests.count == 1)
        #expect(h.store.notices[.helperAnswer(slot: request.slot)] == "Wake the agent before approving.")

        // 3. Subsequent accept succeeds and consumes the request so a fourth call cannot duplicate it.
        await h.transport.enqueue(.receipt(receipt))
        await h.store.answer(request, approve: true)
        try await h.waitUntil {
            h.store.notices.notice(.helperStartWarning)?.helperStartWarning?.message == receipt.result?["warning"]?["message"]?.string
        }
        #expect(!h.store.canAnswer(request))
        await h.store.answer(request, approve: true)
        #expect(await h.transport.executed.count == 3)
    }

    @Test func reissuedDisposeWithNewRequestIDRemainsAnswerableAfterEarlierDecline() async throws {
        let caps = try ContractFixtures.body("capabilities.json")
        let h = try await LiveServiceHarness.start { transport in
            await transport.setEpoch(caps["epoch"]?.string ?? "")
            await transport.setCommands(caps["commands"].arrayValue.compactMap(\.string))
            await transport.setFeature("helperRequests", caps["helperRequests"] ?? .null)
        }
        defer { h.stop() }
        let requests = try ContractFixtures.json("snapshot-helper-requests.json")["value"].arrayValue
        guard case .object(var dispose) = try #require(requests.first { $0["kind"]?.string == "dispose" }) else {
            Issue.record("Missing dispose fixture"); return
        }
        dispose["requestId"] = .string("hdispose_first")
        await h.transport.emit(h.snapshotEvent(["helperRequests": .array([.object(dispose)])]))
        try await h.waitUntil { h.host?.helperRequests.first?.id == "hdispose_first" }
        let first = try #require(h.host?.helperRequests.first)

        await h.transport.enqueue(.completed())
        await h.store.answer(first, approve: false)
        #expect(!h.store.canAnswer(first))

        // A later dispose for the same helper shares `slot` but carries a new `requestId`.
        dispose["requestId"] = .string("hdispose_reissued")
        await h.transport.emit(h.snapshotEvent(["helperRequests": .array([.object(dispose)])]))
        try await h.waitUntil { h.host?.helperRequests.first?.id == "hdispose_reissued" }
        let reissued = try #require(h.host?.helperRequests.first)
        #expect(reissued.slot == first.slot)
        #expect(h.store.canAnswer(reissued))
    }

    @Test func previewShowsLockedScopesAndHistoricalWarningsWithoutChangingPolicyLocally() async throws {
        let app = CompanionPreviewService.autoQuotaPage(projectID: nil, agentID: nil)
        #expect(app.auto?.effective == true)
        #expect(app.providers["claude-code"]?.quota?.modelWindows.first?.name == "Fable")
        #expect(app.providers["codex-cli"]?.quota?.unknownReason == "stale")
        #expect(app.providers["copilot-cli"]?.quota?.unknownReason == "not_supported")
        #expect(app.nextRefreshDelay == 300)
        let project = CompanionPreviewService.autoQuotaPage(projectID: "website", agentID: nil)
        #expect(project.auto?.reason == "project_off")
        let juniper = CompanionPreviewService.autoQuotaPage(projectID: nil, agentID: "juniper")
        #expect(juniper.auto?.reason == "orchestration_off" && juniper.auto?.source == "agent" && juniper.auto?.scopes["agent"]?.value == .enabled(true))
        #expect(juniper.auto?.scopes["persona"] == nil)
        let river = CompanionPreviewService.autoQuotaPage(projectID: nil, agentID: "river")
        #expect(river.auto?.effective == true && river.auto?.reason == nil && river.auto?.scopes["agent"]?.editable == true)
        let dispatcher = CompanionPreviewService.autoQuotaPage(projectID: nil, agentID: CompanionPreviewService.dispatcherTarget.agentID)
        #expect(dispatcher.auto?.scopes.values.allSatisfy { !$0.editable } == true)
        let service = CompanionPreviewService(showsAutoQuota: true)
        #expect(try await service.helperRouting(hostID: "preview-studio", projectID: "clubhouse", agentID: nil).auto?.effective == true)
        let saved = try await service.settings(for: CompanionPreviewService.sleepingTarget)
        #expect(saved.routing?.warning?.message == CompanionPreviewService.previewStartWarning.message)
        #expect(saved.orchestration?.autoHelpers == true && saved.orchestration?.autoHelpersEffective == false && saved.orchestration?.orchestrate == false)
        #expect(CompanionPreviewService.autoQuotaCapability?.modes.contains("auto") == true)
    }

    @Test func allSavedAutoDecisionsUseLabelsAndKeepModelLimitsInformational() throws {
        let fixture = try ContractFixtures.json("helper-routing-auto.json")
        let labels = try CompanionHelperRouting(json: #require(ContractFixtures.json("helper-routing.json")["bare"]?["response"]?["body"])).labels
        guard case .object(let decisions)? = fixture["settingsRouting"] else { Issue.record("Missing saved decisions"); return }
        for (_, value) in decisions {
            let decision = try #require(CompanionHelperRoutingDecision(json: value))
            #expect(decision.reasonText(labels: labels) == value["display"]?["reason"]?.string)
            #expect(decision.decidedAt != nil)
            for code in decision.skipped.values { #expect(CompanionHelperRouting.label(labels, family: "skipped", code: code) != labels["generic"]?["unknownCode"]) }
        }
        let quota = try #require(CompanionHelperQuota(json: ContractFixtures.json("helper-routing-quota.json")["cases"]?["modelWindow"]))
        #expect(quota.modelWindows.first?.window.usedPercent == 99 && quota.state == "known")
        #expect(CompanionHelperRouting.label(labels, family: "quota", code: "future") == labels["generic"]?["unknownCode"])
        let raw = try ContractFixtures.body("capabilities.json")
        let caps = try raw.decode(AnnexCapabilities.self)
        #expect(caps.helperRouting?.quotaStates?.contains("unknown") == true)
        #expect(caps.helperRouting?.unknownReasons?.contains("stale") == true)
        #expect(caps.helperRouting?.quotaSources?.contains("session_event") == true)
        #expect(caps.helperRouting?.autoOffReasons?.contains("persona_off") == false, "Personas were retired (Clubhouse #2901)")
        #expect(caps.helperRouting?.autoOffReasons?.contains("mcp_off") == true, "Kept as a code for older saved decisions")
        #expect(caps.helperRouting?.skipped?.contains("cooling_down") == true)
    }

    @Test func unadvertisedAutoModeCannotWriteAgentOrchestrationOverride() async throws {
        let caps = try ContractFixtures.body("capabilities.json")
        guard case .object(var feature)? = caps["helperRouting"] else { Issue.record("Missing routing capability"); return }
        feature["modes"] = .array([.string("preset")]); feature["scopes"] = .array([.string("app")])
        let page = try #require(ContractFixtures.json("helper-routing.json")["bare"]?["response"]?["body"])
        let h = try await LiveServiceHarness.start { transport in
            await transport.setCommands(caps["commands"].arrayValue.compactMap(\.string))
            await transport.setFeature("helperRouting", .object(feature))
            await transport.setRead("helperRouting", page)
        }
        defer { h.stop() }
        #expect(await serviceErrorText { _ = try await h.service.updateSettings(.init(orchestration: .init(autoHelpers: .clear)), target: h.target, clientCommandID: "c") } != nil)
        #expect(await h.transport.executed.isEmpty)
    }

    @Test func newerRevisionReadSupersedesAnOlderQuotaRead() async throws {
        let original = try CompanionHelperRouting(json: #require(ContractFixtures.json("helper-routing.json")["bare"]?["response"]?["body"]))
        var fresh = original; fresh.revision = "newer-policy"
        let screen = CompanionHelperPresetsScreen()
        await screen.load { original }
        let started = AsyncStream<Void>.makeStream()
        var finishOldRead: CheckedContinuation<CompanionHelperRouting, Never>?
        let older = Task {
            await screen.load {
                await withCheckedContinuation { continuation in
                    finishOldRead = continuation
                    started.continuation.yield(())
                }
            }
        }
        for await _ in started.stream { break }
        await screen.load { fresh }
        finishOldRead?.resume(returning: original)
        await older.value
        #expect(screen.settings?.revision == fresh.revision, "An older response cannot undo a newer read")
        #expect(screen.error == nil)
    }

}
