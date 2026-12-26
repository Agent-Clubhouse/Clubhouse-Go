import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// Answers reads from one fixed result and records everything asked of it, including any command.
private actor ReadOnlyTransport: AnnexTransporting {
    private let result: Result<AnnexJSON, AnnexTransportError>
    private(set) var routes: [String] = []
    private(set) var commands = 0
    init(_ result: Result<AnnexJSON, AnnexTransportError>) { self.result = result }
    func events() -> AsyncThrowingStream<AnnexTransportEvent, Error> { AsyncThrowingStream { $0.finish() } }
    func connect() {}
    func disconnect() {}
    func read(_ route: AnnexReadRoute) throws -> AnnexJSON {
        let name = switch route {
        case .actionsCatalog: "catalog"
        case .actionHistory(let id): "history \(id)"
        case .projectImports: "imports"
        default: "unexpected"
        }
        routes.append(name)
        return try result.get()
    }
    func execute(_ command: AnnexCommand) throws -> AnnexCommandReceipt { commands += 1; throw AnnexTransportError.disconnected }
    func submitGroupRole(_ change: AnnexGroupRoleChange, epoch: String) throws { commands += 1 }
}

struct CompanionActionsAndImportsTests {
    private func json(_ text: String) throws -> AnnexJSON { try JSONDecoder().decode(AnnexJSON.self, from: Data(text.utf8)) }

    @Test func catalogDecodesNamesTriggersOwnersAndLastRun() throws {
        let catalog = try CompanionActionsCatalog(json: json(#"""
        {"usage": [], "context": {"projects": [{"id": "p", "name": "Web"}], "agents": [{"id": "a", "name": "River", "projectId": "p"}],
          "groupProjects": [{"id": "g", "name": "Release"}], "devices": [], "orchestrators": [], "dispatcherName": "Navi"},
         "actions": [
          {"id": "1", "name": "Triage", "revision": "x", "enabled": true, "running": false, "owner": {"kind": "user"}, "nextRunAt": 1800000000000,
           "trigger": {"kind": "schedule", "preset": "weekdays", "cron": "5 9 * * 1-5", "missed": "skip"},
           "steps": [{"kind": "wake", "agentId": "a", "prompt": "Go"}, {"kind": "notify", "text": "ok"}],
           "lastRun": {"id": "r", "actionId": "1", "outcome": "failed", "reason": "No provider", "startedAt": 1700000000000, "chain": [], "steps": [],
                       "trigger": {"kind": "schedule", "at": 1700000000000}}},
          {"id": "2", "name": "Idle", "enabled": false, "running": false, "owner": {"kind": "group_project", "groupProjectId": "g"}, "offReason": "Empty",
           "trigger": {"kind": "event", "event": "agent.idle", "delayMinutes": 90, "source": {"kind": "agent", "agentId": "a"}}, "steps": []},
          {"id": "3", "name": "Commit", "enabled": true, "running": true, "owner": {"kind": "dispatcher"},
           "trigger": {"kind": "event", "event": "git.commit", "branch": "main", "delayMinutes": 60, "source": {"kind": "project", "projectId": "p"}},
           "steps": [{"kind": "quick", "projectId": "p", "prompt": "x"}]},
          {"id": "4", "name": "Hidden", "enabled": true, "owner": {"kind": "app"}, "trigger": {"kind": "once", "at": 1}, "steps": []}
        ]}
        """#))
        #expect(catalog.actions.map(\.id) == ["1", "2", "3"])
        let first = catalog.actions[0]
        #expect(first.trigger == .schedule("Weekdays at 9:05 AM"))
        #expect(first.steps == "Wake River with a prompt, then notify you")
        #expect(first.scope == "You" && first.stateLabel == "Enabled")
        #expect(first.nextRunAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(first.lastRun?.outcome == .failed && first.lastRun?.reason == "No provider")
        #expect(catalog.actions[1].trigger.summary == "When River goes idle for 90 minutes")
        #expect(catalog.actions[1].scope == "Group project Release" && catalog.actions[1].stateLabel == "Paused")
        #expect(catalog.actions[2].trigger.summary == "1 hour after Web gets a new commit (main)")
        #expect(catalog.actions[2].scope == "Navi" && catalog.actions[2].stateLabel == "Running")
    }

    @Test func duplicateAgentNamesKeepTheFirstUsableNameForEveryStep() throws {
        let catalog = try CompanionActionsCatalog(json: json(#"""
        {"context":{"agents":[{"id":"a","name":" "},{"id":"a","name":" River "},{"id":"a","name":"Other"}]},
         "actions":[{"id":"first","steps":[{"kind":"wake","agentId":"a"},{"kind":"message","agentId":"a"}]},
                    {"id":"second","steps":[]}]}
        """#))
        #expect(catalog.actions.map(\.steps) == ["Wake River, then message River", nil])
    }

    @Test func futureActionValuesKeepTheirRowsWithReadableLabels() throws {
        let catalog = try CompanionActionsCatalog(json: json(#"""
        {"actions": [
          {"id": "new", "name": "New", "enabled": true, "owner": {"kind": "shared_team"}, "trigger": {"kind": "calendar_event"},
           "steps": [{"kind": "open_pull_request"}], "lastRun": {"id": "r", "outcome": "timed_out", "trigger": {"kind": "voice_call"}, "steps": "bad"}},
          {"id": "event", "trigger": {"kind": "event", "event": "agent.day_dreamed", "source": 4}},
          {"id": "bare"}, {"name": "No ID"}, 7
        ]}
        """#))
        #expect(catalog.actions.map(\.id) == ["new", "event", "bare"])
        #expect(catalog.actions[0].trigger == .other("Calendar event"))
        #expect(catalog.actions[0].scope == "Shared team" && catalog.actions[0].steps == "Open pull request")
        #expect(catalog.actions[0].lastRun?.outcome.label == "Timed out" && catalog.actions[0].lastRun?.trigger == "Voice call")
        #expect(catalog.actions[1].trigger.summary == "On event: Agent day dreamed")
        #expect(catalog.actions[2].name == "Untitled action" && catalog.actions[2].trigger == .other("Unknown"))
        #expect(throws: AnnexTransportError.malformedResponse) { try CompanionActionsCatalog(json: .object([:])) }
    }

    @Test func schedulesReadInPlainWordsAndFallBackToTheCronLine() {
        let cases = ["0 0 * * *": "Every day at 12:00 AM", "30 12 * * 1": "Mondays at 12:30 PM", "0 8 * * 7": "Sundays at 8:00 AM",
                     "0 * * * *": "Every hour", "15 * * * *": "Every hour at 15 minutes past", "": "On a schedule",
                     "*/5 * * * *": "Custom schedule: */5 * * * *", "0 9 1 * *": "Custom schedule: 0 9 1 * *",
                     "0 25 * * *": "Custom schedule: 0 25 * * *", "nonsense": "Custom schedule: nonsense"]
        for (cron, text) in cases { #expect(CompanionActionTrigger.scheduleText(cron: cron) == text) }
    }

    @Test func historyDecodesEveryOutcomeAndUnknownOnes() throws {
        let known = ["running", "done", "failed", "cancelled", "skipped", "throttled", "expired", "uncertain"]
        let rows = (known + ["paused_by_host"]).map { #"{"id": "\#($0)", "outcome": "\#($0)", "trigger": {"kind": "manual", "detail": "By you"}, "startedAt": 1e300}"# }
        let history = try CompanionActionHistory(json: json("[\(rows.joined(separator: ","))]"))
        #expect(history.runs.count == 9)
        #expect(history.runs.dropLast().allSatisfy { if case .unknown = $0.outcome { false } else { true } })
        #expect(history.runs.last?.outcome == .unknown("paused_by_host") && history.runs.last?.outcome.label == "Paused by host")
        #expect(history.runs.allSatisfy { $0.startedAt == nil && $0.trigger == "Run now" && $0.triggerDetail == "By you" })
        let run = try #require(try CompanionActionHistory(json: json(#"""
        [{"id": "r", "outcome": "done", "startedAt": 1700000000000, "endedAt": 1700000005000, "trigger": {"kind": "catch_up"},
          "steps": [{"kind": "message", "outcome": "done", "detail": "Told River", "delivery": "queued"}, {"kind": "beam", "outcome": "lost"}]}]
        """#)).runs.first)
        #expect(run.endedAt == Date(timeIntervalSince1970: 1_700_000_005) && run.trigger == "Missed schedule time")
        #expect(run.steps == [.init(label: "Message agent", outcome: .done, detail: "Told River", delivery: "Queued"),
                              .init(label: "Beam", outcome: .unknown("lost"))])
        #expect(throws: AnnexTransportError.malformedResponse) { try CompanionActionHistory(json: .object([:])) }
    }

    @Test func actionIDsStayOneEncodedPathComponent() throws {
        let endpoint = try AnnexEndpoint(host: "example.test", port: 4321)
        let url = try endpoint.url(path: AnnexReadRoute.actionHistoryPath("a/b?c#d %é"))
        #expect(url.absoluteString == "https://example.test:4321/api/v1/actions/history/a%2Fb%3Fc%23d%20%25%C3%A9")
        #expect(url.query == nil && url.fragment == nil)
        for bad in ["", String(repeating: "x", count: 201)] {
            #expect(throws: AnnexTransportError.invalidEndpoint) { try AnnexReadRoute.actionHistoryPath(bad) }
        }
        #expect(throws: AnnexTransportError.invalidEndpoint) { try endpoint.url(path: AnnexReadRoute.actionHistoryPath("..")) }
    }

    @Test func importsDecodeAcrossAllPhasesAndUnknownOnes() throws {
        let running = ["reserved", "initializing", "fetching", "checking_out", "cloned", "registering"]
        let settled = ["completed", "partial", "cancelled", "interrupted", "failed", "verifying_signature"]
        let rows = (settled + running).map { #"{"id": "\#($0)", "phase": "\#($0)", "progress": 40, "recovery": "Next"}"# }
        let imports = try #require(try CompanionProjectImport.read(json: json(#"{"status": "completed", "imports": [\#(rows.joined(separator: ","))]}"#)).value)
        #expect(imports.map(\.id) == running + settled, "Running first, otherwise in the computer's order")
        #expect(imports.filter(\.isRunning).map(\.id) == running)
        #expect(imports.last?.phase == .unknown("verifying_signature") && imports.last?.statusLabel == "Verifying signature")
        #expect(imports.dropLast().allSatisfy { if case .unknown = $0.phase { false } else { true } })
    }

    @Test func importsKeepDesktopOrderForTiedDatesWithinEachGroup() throws {
        let imports = try #require(try CompanionProjectImport.read(json: json(#"""
        {"imports": [
          {"id":"finished","phase":"completed","updatedAt":300},
          {"id":"old","phase":"cloned","updatedAt":100},
          {"id":"z","phase":"fetching","updatedAt":200},
          {"id":"missing","phase":"failed"},
          {"id":"a","phase":"reserved","updatedAt":200},
          {"id":"also-finished","phase":"failed","updatedAt":300}
        ]}
        """#)).value)
        #expect(imports.map(\.id) == ["z", "a", "old", "finished", "also-finished", "missing"])
    }

    @Test func importReceiptKeepsItsPlanFailureAgentAndRetirement() throws {
        let item = try #require(CompanionProjectImport(json: json(#"""
        {"id": "i", "phase": "fetching", "updatedAt": 1700000000000, "cloneCompleted": true, "projectId": "p", "progress": 140,
         "reason": "git_failed", "failedAt": "checking_out", "message": "Check access", "recovery": "Inspect it", "agentRecovery": "Reuse it",
         "plan": {"url": "https://github.com/acme/site.git", "branch": "dev", "commit": "0123456789abcdef", "destination": "/work/site"},
         "agentCreation": {"key": "k", "requestId": "r", "phase": "completed", "agentId": "lead", "receiptSaved": false},
         "retirement": {"id": "x", "phase": "pending", "reviewedAt": 1700000001000}}
        """#)))
        #expect(item.name == "acme/site" && item.shortCommit == "0123456789")
        #expect(item.plan == .init(url: "https://github.com/acme/site.git", branch: "dev", commit: "0123456789abcdef", destination: "/work/site"))
        #expect(item.cloneCompleted && item.projectID == "p" && item.progress == nil)
        #expect(item.failedAt == .checkingOut && item.reason == "git_failed" && item.message == "Check access")
        #expect(item.recovery == "Inspect it" && item.agentRecovery == "Reuse it")
        #expect(item.agentCreation?.agentID == "lead" && item.agentOutcome == "Created, but its receipt wasn't saved")
        #expect(!item.isRunning && item.statusLabel == "Release pending", "A released import never shows progress")
        let future = try #require(CompanionProjectImport(json: json(#"{"id": "f", "agentCreation": {"phase": "awaiting_review"}, "retirement": {"phase": "on_hold"}, "plan": null}"#)))
        #expect(future.agentOutcome == "Awaiting review" && future.statusLabel == "On hold" && future.name == "Repository")
    }

    @Test func aRefusedImportListIsUnavailableInTheComputersWords() throws {
        #expect(try CompanionProjectImport.read(json: json(#"{"status": "refused", "reason": "x", "message": "Not now"}"#)) == .unavailable("Not now"))
        #expect(throws: AnnexTransportError.malformedResponse) { try CompanionProjectImport.read(json: json(#"{"status": "completed"}"#)) }
    }

    @Test func olderOrUnsharedComputersAreCalmlyUnavailable() async throws {
        for (error, actions, imports) in [
            (AnnexTransportError.rejected(status: 404, code: nil), CompanionRemoteCopy.actionsUnavailable, CompanionRemoteCopy.importsUnavailable),
            (.rejected(status: 405, code: nil), CompanionRemoteCopy.actionsUnavailable, CompanionRemoteCopy.importsUnavailable),
            (.forbidden, CompanionRemoteCopy.actionsNotShared, CompanionRemoteCopy.importsNotShared)
        ] {
            let transport = ReadOnlyTransport(.failure(error))
            #expect(try await transport.readActionsCatalog() == .unavailable(actions))
            #expect(try await transport.readActionHistory(actionID: "a") == .unavailable(actions))
            #expect(try await transport.readProjectImports() == .unavailable(imports))
        }
        let refused = ReadOnlyTransport(.failure(.rejected(status: 409, code: nil, message: "Imports are busy")))
        #expect(try await refused.readProjectImports() == .unavailable("Imports are busy"))
        // A real failure still surfaces, so the page can offer a retry.
        await #expect(throws: CompanionServiceError.self) { _ = try await ReadOnlyTransport(.failure(.rejected(status: 500, code: nil))).readProjectImports() }
        await #expect(throws: AnnexTransportError.disconnected) { _ = try await ReadOnlyTransport(.failure(.disconnected)).readActionsCatalog() }
    }

    @Test func readsNeverSendACommand() async throws {
        let catalog = ReadOnlyTransport(.success(.object(["actions": .array([])])))
        _ = try await catalog.readActionsCatalog()
        let history = ReadOnlyTransport(.success(.array([])))
        _ = try await history.readActionHistory(actionID: "a/b")
        let imports = ReadOnlyTransport(.success(.object(["imports": .array([])])))
        _ = try await imports.readProjectImports()
        #expect(await catalog.routes == ["catalog"])
        #expect(await history.routes == ["history a/b"])
        #expect(await imports.routes == ["imports"])
        for transport in [catalog, history, imports] { #expect(await transport.commands == 0) }
    }

    @Test func anyReadThatFindsARunningImportStartsRepeating() {
        let running = [CompanionProjectImport(id: "r", phase: .fetching)], idle = [CompanionProjectImport(id: "i", phase: .completed)]
        func repeats(_ state: CompanionHostReadState<[CompanionProjectImport]>, connected: Bool = true, active: Bool = true) -> Bool {
            state.repeats(connected: connected, active: active) { $0.contains(where: \.isRunning) }
        }
        var refreshed = CompanionHostReadState<[CompanionProjectImport]>()
        #expect(!repeats(refreshed))
        refreshed.apply(.available(idle))
        #expect(!repeats(refreshed))
        refreshed.apply(.available(running))
        #expect(repeats(refreshed), "Idle, then a pull to refresh finds one running")
        #expect(!repeats(refreshed, connected: false) && !repeats(refreshed, active: false))
        refreshed.fail("Busy")
        #expect(repeats(refreshed), "One failed refresh doesn't stop following a running import")
        refreshed.apply(.available(idle))
        #expect(!repeats(refreshed))

        var retried = CompanionHostReadState<[CompanionProjectImport]>()
        retried.fail("Busy")
        #expect(!repeats(retried))
        retried.apply(.available(running))
        #expect(repeats(retried), "A failure, then Try again finds one running")
        retried.apply(.unavailable("Older"))
        #expect(!repeats(retried))
    }

    @Test func onlyAConnectedRunningImportShowsProgress() {
        let running = CompanionProjectImport(id: "r", phase: .cloned), done = CompanionProjectImport(id: "d", phase: .completed)
        #expect(running.showsProgress(connected: true) && !running.showsProgress(connected: false))
        #expect(!done.showsProgress(connected: true))
    }

    @Test func limitsAndExtraConditionsAreShown() throws {
        let actions = try CompanionActionsCatalog(json: json(#"""
        {"context": {"groupProjects": [{"id": "g", "name": "Release"}]}, "actions": [
          {"id": "1", "maxRuns": 5, "runsUsed": 2, "trigger": {"kind": "event", "event": "group_project.message_posted",
            "source": {"kind": "group_project", "groupProjectId": "g", "topic": "status"}, "coalesceSeconds": 30,
            "throttle": {"maxRuns": 1, "perMinutes": 60}, "afterLocalTime": "09:30", "oncePerDay": true}},
          {"id": "2", "maxRuns": 1, "runsUsed": 4, "endsAt": 1800000000000,
           "trigger": {"kind": "event", "event": "app.returned", "absenceMinutes": 45, "source": {"kind": "app"}, "throttle": "new shape"}},
          {"id": "3", "trigger": {"kind": "event", "event": "app.started", "source": {"kind": "app"}, "oncePerDay": false}}
        ]}
        """#)).actions
        #expect(actions[0].trigger.summary == "When Release gets a message, topic status, grouped for 30 seconds, at most 1 run per 1 hour, at or after 9:30 AM, once per day")
        #expect(actions[0].limits == "3 of 5 runs left")
        #expect(actions[1].trigger.summary == "When Clubhouse returns to use, after at least 45 minutes away, more conditions on your computer")
        #expect(actions[1].runsLeft == .init(remaining: 0, maximum: 1) && actions[1].endsAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(actions[1].limits?.hasPrefix("0 of 1 run left. Ends ") == true)
        #expect(actions[2].trigger.summary == "When Clubhouse starts" && actions[2].limits == nil)
    }

    @Test func aFailedRefreshKeepsTheLastRowsAndUnavailableClearsThem() {
        var state = CompanionHostReadState<Int>()
        #expect(state.isWaiting)
        state.apply(.available(3))
        state.fail("Offline")
        #expect(state.value == 3 && state.error == "Offline")
        state.apply(.unavailable("Older"))
        #expect(state.value == nil && state.unavailable == "Older" && state.error == nil && !state.isWaiting)
    }

    @MainActor @Test func previewSamplesDecodeAndOtherComputersAreUnavailable() async throws {
        let service = CompanionPreviewService(), host = CompanionPreviewService.target.hostID
        let actions = try #require(try await service.readActionsCatalog(hostID: host).value?.actions)
        #expect(actions.count == 3 && actions.contains { !$0.enabled })
        #expect(try await service.readActionHistory(hostID: host, actionID: actions[0].id).value?.runs.count == 3)
        #expect(try await service.readProjectImports(hostID: host).value?.first?.progress == 42)
        #expect(try await service.readActionsCatalog(hostID: "older") == .unavailable(CompanionRemoteCopy.actionsUnavailable))
        #expect(try await service.readProjectImports(hostID: "older") == .unavailable(CompanionRemoteCopy.importsUnavailable))
    }
}
