import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport
@testable import CompanionDomain

/// A paired computer whose snapshot and `app_update:changed` events drive the real live service and store.
@MainActor private struct Spec22Desktop {
    let live: LiveServiceHarness

    static func start(update: AnnexJSON, grants: [AnnexJSON] = [], dispatcherEnabled: Bool = true) async throws -> Self {
        guard case .object(var payload)? = try ContractFixtures.json("snapshot.json")["frame"]?["payload"],
              case .object(let capabilities) = try ContractFixtures.body("capabilities.json") else {
            throw AnnexTransportError.malformedResponse
        }
        let dispatcherFixture = try ContractFixtures.json("snapshot-dispatcher.json")
        guard case .object(var dispatcher)? = dispatcherFixture["value"] ?? dispatcherFixture["frame"]?["payload"]?["dispatcher"] else {
            throw AnnexTransportError.malformedResponse
        }
        dispatcher["enabled"] = .bool(dispatcherEnabled)
        payload["dispatcher"] = .object(dispatcher)
        payload["appUpdate"] = update
        payload["grantRequests"] = .array(grants)
        let snapshot = envelope(payload, epoch: "epoch")
        let live = try await LiveServiceHarness.start { transport in
            for (key, value) in capabilities where key != "epoch" { await transport.setCapability(key, value) }
            await transport.setSnapshotOnConnect { snapshot }
        }
        try await live.waitUntil { live.host?.canControl == true && live.host?.appUpdate != nil }
        return Self(live: live)
    }

    private static func envelope(_ payload: [String: AnnexJSON], epoch: String) -> AnnexEnvelope {
        var envelope = AnnexEnvelope(type: "snapshot", payload: .object(payload), lastSeq: 0, epoch: epoch)
        envelope.controlEpoch = epoch
        return envelope
    }

    /// Reconnects to the computer as a restarted process with no pending requests.
    func restart(epoch: String, update: AnnexJSON) async throws {
        guard case .object(var payload)? = try ContractFixtures.json("snapshot.json")["frame"]?["payload"] else {
            throw AnnexTransportError.malformedResponse
        }
        payload["appUpdate"] = update
        payload["grantRequests"] = .array([])
        let snapshot = Self.envelope(payload, epoch: epoch)
        await live.transport.setEpoch(epoch)
        await live.transport.setSnapshotOnConnect { snapshot }
        await live.service.reconnect(hostID: LiveServiceHarness.hostID)
    }

    func push(_ update: AnnexJSON) async {
        var envelope = AnnexEnvelope(type: "app_update:changed", payload: update, epoch: "epoch")
        envelope.controlEpoch = "epoch"
        await live.transport.emit(.message(envelope))
    }

    func commands() async -> [AnnexCommand.Kind] { await live.transport.executed.map(\.kind) }
}

private actor Spec22Collector: AnnexOTLPTransport {
    private(set) var requests: [URLRequest] = []
    func send(_ request: URLRequest) -> AnnexOTLPResponse {
        requests.append(request)
        return .init(status: 200)
    }
}

@Suite("Behavior spec 22: updates, diagnostics and telemetry") @MainActor
struct BehaviorSpec22UpdatesDiagnosticsTelemetryTests {
    private func cases(_ key: String) throws -> [(inputs: AnnexJSON, expected: AnnexJSON)] {
        let fixture = try BehaviorSpecFixtures.json("updates-diagnostics-and-telemetry.json")
        let entries = try #require(BehaviorSpecFixtures.array(fixture[key]))
        #expect(!entries.isEmpty)
        return try entries.map { (try #require($0["inputs"]), try #require($0["expected"])) }
    }

    private func number(_ value: AnnexJSON?) -> Double? {
        switch value {
        case .integer(let value)?: Double(value)
        case .number(let value)?: value
        default: nil
        }
    }

    private func update(_ state: String, current: String = "1.0.0", available: String? = "1.1.0",
                        progress: AnnexJSON = .integer(100), request: AnnexJSON = .null) -> AnnexJSON {
        .object(["state": .string(state), "currentVersion": .string(current),
                 "availableVersion": available.map(AnnexJSON.string) ?? .null,
                 "downloadProgress": progress, "reason": .null, "request": request])
    }

    private func request(_ state: String, id: String, error: String? = nil) -> AnnexJSON {
        .object(["requestId": .string(id), "state": .string(state), "version": .string("1.1.0"),
                 "expiresAt": .null, "error": error.map(AnnexJSON.string) ?? .null])
    }

    // MARK: Updates

    @Test func downloadProgressIsShownWithoutRequestingARestart() async throws {
        for (inputs, expected) in try cases("downloadProgress") {
            let current = try #require(inputs["currentVersion"]?.string)
            let available = try #require(inputs["availableVersion"]?.string)
            let percent = try #require(inputs["percent"])
            let desktop = try await Spec22Desktop.start(update: update("none", current: current, available: nil, progress: .integer(0)))
            defer { desktop.live.stop() }
            // The person's own check starts it, and its receipt is held while the Desktop reports progress.
            await desktop.live.transport.enqueue(.heldCompleted(
                update("downloading", current: current, available: available, progress: .integer(0))))
            let checking = Task { await desktop.live.store.checkAppUpdate(hostID: LiveServiceHarness.hostID) }
            try await desktop.live.waitUntil {
                guard let command = await desktop.live.transport.executed.first else { return false }
                return await desktop.live.transport.isCommandHeld(command.commandID)
            }
            #expect(await desktop.commands() == [.checkAppUpdate])
            await desktop.push(update("downloading", current: current, available: available, progress: percent))
            try await desktop.live.waitUntil { desktop.live.host?.appUpdate?.state == .downloading }

            let shown = try #require(desktop.live.host?.appUpdate)
            #expect(shown.state.rawValue == expected["state"]?.string)
            #expect(shown.currentVersion == expected["currentVersion"]?.string)
            #expect(shown.availableVersion == expected["availableVersion"]?.string)
            #expect(shown.downloadProgress == number(expected["downloadProgress"]))
            #expect(shown.reason == expected["reason"]?.string)
            #expect((shown.request == nil) == (expected["request"] == .null))
            #expect(CompanionAppUpdateText.status(shown) == "Downloading \(available): 42.5%")
            #expect(desktop.live.host?.canRequestAppUpdate == false)
            #expect(desktop.live.store.appUpdateChecksInFlight.contains(LiveServiceHarness.hostID))
            #expect(desktop.live.host?.appUpdateApproval == nil && desktop.live.host?.grantRequests.isEmpty == true)

            // The receipt's older figures do not replace the progress already shown.
            await desktop.live.transport.releaseCommand()
            await checking.value
            #expect(desktop.live.store.appUpdateChecksInFlight.isEmpty)
            #expect(desktop.live.host?.appUpdate == shown)

            await desktop.push(update("ready", current: current, available: available))
            try await desktop.live.waitUntil { desktop.live.host?.appUpdate?.state == .ready }
            #expect(desktop.live.host?.appUpdate?.currentVersion == current)
            #expect(desktop.live.host?.appUpdateApproval == nil)
            #expect(await desktop.commands() == [.checkAppUpdate], "A check never requests or approves a restart")
        }
    }

    /// Dispatcher-off parity: Desktop owns app update requests independently of Dispatcher (#4042).
    @Test(arguments: [true, false]) func aReadyUpdateCanBeRequestedWhetherOrNotDispatcherIsOn(dispatcherEnabled: Bool) async throws {
        let inputs = try #require(try cases("downloadProgress").first).inputs
        let ready = update("ready", current: try #require(inputs["currentVersion"]?.string),
                           available: try #require(inputs["availableVersion"]?.string))
        let desktop = try await Spec22Desktop.start(update: ready, dispatcherEnabled: dispatcherEnabled)
        defer { desktop.live.stop() }
        #expect(desktop.live.host?.canRequestAppUpdate == true)
        await desktop.live.transport.enqueue(.completed(request("pending_approval", id: "grant_1")))
        await desktop.live.store.requestAppUpdate(hostID: LiveServiceHarness.hostID)
        #expect(await desktop.commands() == [.requestAppUpdate])

        await desktop.push(update("ready", request: request("pending_approval", id: "grant_1")))
        try await desktop.live.waitUntil { desktop.live.host?.appUpdate?.request != nil }
        #expect(desktop.live.host?.canRequestAppUpdate == false)
        await desktop.live.store.requestAppUpdate(hostID: LiveServiceHarness.hostID)
        #expect(await desktop.commands().count == 1)
    }

    /// Which agents are working when the answer arrives is decided on the Desktop. Go's contract is to send the
    /// reviewed choice once, follow the Desktop's state and never retry on its own.
    @Test func restartNeedsAnExplicitChoiceAndFollowsTheDesktopState() async throws {
        for (inputs, expected) in try cases("restartApprovals") {
            let approvalFixture = try ContractFixtures.json("snapshot-app-update-approval.json")
            guard case .object(var grant)? = approvalFixture["grantRequest"],
                  case .object(var review)? = grant["update"] else { throw AnnexTransportError.malformedResponse }
            let id = try #require(grant["requestId"]?.string)
            let reviewed = try #require(BehaviorSpecFixtures.stringArray(inputs["reviewedAgents"]))
            review["workingAgents"] = .array(reviewed.map { .object(["agentId": .string($0), "name": .string($0)]) })
            grant["update"] = .object(review)
            let desktop = try await Spec22Desktop.start(
                update: update("ready", request: request("pending_approval", id: id)), grants: [.object(grant)])
            defer { desktop.live.stop() }
            try await desktop.live.waitUntil { desktop.live.host?.appUpdateApproval != nil }
            let approval = try #require(desktop.live.host?.appUpdateApproval)
            #expect(approval.update?.version == "1.1.0")
            #expect(approval.update?.workingAgents.map(\.name) == reviewed)

            let mode = inputs["mode"]?.string.flatMap(AnnexUpdateMode.init(rawValue:))
            await desktop.live.transport.enqueue(.completed(.object(
                ["requestId": .string(id), "kind": .string("call"), "answer": .string("allow_once")])))
            await desktop.live.store.answer(approval, with: .allowOnce, updateMode: mode)
            let answered = await desktop.commands()
            let after = try #require(expected["stateAfterAnswer"]?.string)
            if let mode {
                #expect(answered == [.answerGrant(requestID: id, answer: .allowOnce, updateMode: mode)])
                let failure = after == "failed" ? "More agents are working. Review a new request." : nil
                await desktop.push(update("ready", request: request(after, id: id, error: failure)))
                try await desktop.live.waitUntil { desktop.live.host?.appUpdate?.request?.state.rawValue == after }
                if let failure {
                    let failed = try #require(desktop.live.host?.appUpdate?.request)
                    #expect(CompanionAppUpdateText.requestState(failed) == failure)
                }
            } else {
                #expect(answered.isEmpty)
                #expect(desktop.live.store.notices[.grantAnswer(slot: approval.slot)]?.contains("Restart now or When idle") == true)
                #expect(desktop.live.host?.appUpdate?.request?.state.rawValue == after)
            }

            if inputs["cancel"] == .bool(true) {
                #expect(desktop.live.host?.appUpdate?.request?.canCancel == true)
                await desktop.live.transport.enqueue(.completed(request("cancelled", id: id)))
                await desktop.live.store.cancelAppUpdate(hostID: LiveServiceHarness.hostID)
                #expect(await desktop.commands().last == .cancelAppUpdate(requestID: id))
                await desktop.push(update("ready", request: request("cancelled", id: id)))
                try await desktop.live.waitUntil { desktop.live.host?.appUpdate?.request?.state == .cancelled }
            }

            let final = try #require(desktop.live.host?.appUpdate?.request)
            #expect(final.state.rawValue == expected["finalState"]?.string)
            // A settled request leaves no approval behind and permits only a new, explicit request.
            #expect((desktop.live.host?.appUpdateApproval == nil) == !(final.state == .pendingApproval))
            #expect(desktop.live.host?.canRequestAppUpdate == !final.isActive)
            #expect(await desktop.commands().count == (mode == nil ? 0 : inputs["cancel"] == .bool(true) ? 2 : 1))
        }
    }

    /// Desktop-only: answering the installer prompt and removing private installer detail from the error.
    /// Go has no command for the former; it shows the Desktop's error verbatim and does not retry.
    @Test func anInstallerFailureIsReportedAndNotRetried() async throws {
        for (_, expected) in try cases("installerDecision") {
            let state = try #require(expected["state"]?.string)
            let error = try #require(expected["error"]?.string)
            let desktop = try await Spec22Desktop.start(update: update("ready", request: request("restarting", id: "grant_1")))
            defer { desktop.live.stop() }
            #expect(desktop.live.host?.appUpdate?.request?.canCancel == false)
            await desktop.push(update("ready", request: request(state, id: "grant_1", error: error)))
            try await desktop.live.waitUntil { desktop.live.host?.appUpdate?.request?.state.rawValue == state }
            let failed = try #require(desktop.live.host?.appUpdate?.request)
            #expect(CompanionAppUpdateText.requestState(failed) == error)
            #expect(!failed.isActive)
            #expect(await desktop.commands().isEmpty)
        }
    }

    @Test func reconnectingAfterALostApprovalReplyShowsTheRunningVersionWithoutResending() async throws {
        let entry = try #require(try cases("downloadProgress").first)
        let previous = try #require(entry.inputs["currentVersion"]?.string)
        let reviewed = try #require(entry.inputs["availableVersion"]?.string)
        let approvalFixture = try ContractFixtures.json("snapshot-app-update-approval.json")
        let grant = try #require(approvalFixture["grantRequest"])
        let id = try #require(grant["requestId"]?.string)
        let desktop = try await Spec22Desktop.start(
            update: update("ready", current: previous, available: reviewed, request: request("pending_approval", id: id)),
            grants: [grant])
        defer { desktop.live.stop() }
        try await desktop.live.waitUntil { desktop.live.host?.appUpdateApproval != nil }
        let approval = try #require(desktop.live.host?.appUpdateApproval)
        await desktop.live.transport.enqueue(.thrown(.commandOutcomeUnknown(commandID: "lost")))
        await desktop.live.store.answer(approval, with: .allowOnce, updateMode: .now)
        #expect(await desktop.commands().count == 1)

        // The same trusted computer returns as a new process running the reviewed version.
        try await desktop.restart(epoch: "epoch-2", update: update("none", current: reviewed, available: nil))
        try await desktop.live.waitUntil { desktop.live.host?.appUpdate?.currentVersion == reviewed }
        #expect(desktop.live.host?.appUpdate?.request == nil)
        #expect(desktop.live.host?.appUpdateApproval == nil && desktop.live.host?.grantRequests.isEmpty == true)
        #expect(await desktop.commands().count == 1, "The approval is not sent again")
    }

    // MARK: Usage

    /// Turn de-duplication and aggregation are Desktop-only; Go renders the rolled-up figures it receives.
    @Test func usageKeepsZeroUnknownAndEmptyDistinct() throws {
        for (_, expected) in try cases("usage") {
            let turns = try #require(expected["turns"]?.integer)
            let missing = try #require(expected["missingOutput"]?.integer)
            let row: [String: AnnexJSON] = [
                "role": .string("helper"), "turns": .integer(turns), "turnsWithoutUsage": .integer(0),
                "turnsWithoutId": .integer(0), "output": expected["output"] ?? .null,
                "reasoning": expected["reasoning"] ?? .null, "missing": .object(["output": .integer(missing)])]
            let summary = try CompanionUsageSummary(json: .object([
                "days": .integer(1), "since": .string("2026-12-28"), "providers": .array([]),
                "roles": .array([.object(row)]), "otherProviders": .array([]),
                "noLines": .bool(turns == 0), "linesRecorded": .bool(true)]))
            let totals = try #require(summary.roles.first?.totals)
            #expect(totals.turns == Int(turns))
            #expect(totals.output == number(expected["output"]))
            #expect(totals.reasoning == number(expected["reasoning"]))
            #expect(totals.missing["output"] == Int(missing))
            if turns == 0 {
                #expect(totals.summaryText == "No usage logged")
            } else {
                let output = try #require(expected["output"]?.integer)
                #expect(totals.summaryText.contains("\(output) output, unknown reasoning"))
                #expect(totals.summaryText.hasPrefix(turns == 1 ? "1 turn," : "\(turns) turns,"))
            }
        }
    }

    /// The expected sentences are Desktop's `periodText` and `partialHistoryText` (`usage-format.ts`).
    @Test func partialUsageHistoryIsLabelledAsALowerBound() throws {
        let day = try #require(try cases("usage").first?.inputs["day"]?.string)
        let dates = Date.ISO8601FormatStyle().year().month().day()
        let later = try dates.parse(day).addingTimeInterval(2 * 86_400).formatted(dates)
        let lead = "Some turns since \(day) (UTC) may be missing, so these totals are a lower bound."
        func summary(_ extra: [String: AnnexJSON], recorded: Bool = true) throws -> CompanionUsageSummary {
            var fields: [String: AnnexJSON] = [
                "days": .integer(7), "since": .string(day), "providers": .array([]), "roles": .array([]),
                "otherProviders": .array([]), "noLines": .bool(false), "linesRecorded": .bool(recorded)]
            fields.merge(extra) { _, new in new }
            return try CompanionUsageSummary(json: .object(fields))
        }
        let older = try summary([:])
        #expect(older.coverageStart == nil && older.partialHistory == nil)
        #expect(older.periodText == "Since \(day) (UTC)" && older.partialHistoryText == nil)

        let gap: [String: AnnexJSON] = ["partialHistory": .bool(true), "coverageStart": .string(later)]
        let partial = try summary(gap)
        #expect(partial.coverageStart == later)
        #expect(partial.periodText == "Since \(day) (UTC) · partial")
        #expect(partial.partialHistoryText == lead
            + " Usage history has no known gap from \(later) (UTC). Turns recorded before then are still counted.")
        #expect(try summary(gap, recorded: false).partialHistoryText == lead)
        #expect(try summary(["partialHistory": .bool(true)]).partialHistoryText == lead)
        #expect(try summary(["partialHistory": .bool(false), "coverageStart": .string(day)]).partialHistoryText == nil)
    }

    @Test func usageFollowsTheSelectedComputer() async throws {
        let entries = try cases("usage")
        let day = try #require(entries.first?.inputs["day"]?.string)
        func summary(_ turns: Int64) -> AnnexJSON {
            .object(["days": .integer(1), "since": .string(day), "providers": .array([]), "otherProviders": .array([]),
                     "roles": .array([.object(["role": .string("helper"), "turns": .integer(turns),
                        "turnsWithoutUsage": .integer(0), "turnsWithoutId": .integer(0)])]),
                     "noLines": .bool(false), "linesRecorded": .bool(true)])
        }
        let firstTurns = try #require(entries[0].expected["turns"]?.integer)
        let secondTurns = try #require(entries[1].expected["turns"]?.integer)
        let h = try await LiveServiceHarness.start(configure: { await $0.setRead("other", summary(firstTurns)) })
        defer { h.stop() }
        let secondID = "fe:dc:ba:98:76:54:32:10:fe:dc:ba:98:76:54:32:10"
        let second = await ScriptedAnnexTransport()
        await second.setRead("other", summary(secondTurns))
        let trusted = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.2", port: 8443), verifiedHostID: secondID,
                                           verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "02", count: 32)))
        await h.service.register(.init(host: trusted, alias: "Travel", transport: second))
        defer { h.service.remove(hostID: secondID) }
        try await h.waitUntil { h.store.hosts.first { $0.id == secondID }?.connection == .connected }

        for (hostID, turns) in [(LiveServiceHarness.hostID, firstTurns), (secondID, secondTurns),
                                (LiveServiceHarness.hostID, firstTurns)] {
            let read = try #require(try await h.store.usageSummary(hostID: hostID, days: 1))
            #expect(read.since == day)
            #expect(read.roles.map { Int64($0.totals.turns) } == [turns], "One computer's totals, never a sum")
        }
    }

    // MARK: Diagnostics and telemetry

    private func settings(_ telemetry: AnnexTelemetry) throws -> (AnnexDiagnosticSettings, UserDefaults, String) {
        let suite = "spec22-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        return (AnnexDiagnosticSettings(defaults: defaults, telemetry: telemetry), defaults, suite)
    }

    @Test func aDiagnosticsExportOmitsPrivateContentAndDoesNotEnableExport() throws {
        for (inputs, expected) in try cases("diagnostics") {
            let conversation = try #require(inputs["conversation"]?.string)
            let credential = try #require(inputs["credential"]?.string)
            let operation = try #require(inputs["operation"]?.string.flatMap(AnnexDiagnosticOperation.init(rawValue:)))
            let telemetry = AnnexTelemetry()
            let (settings, defaults, suite) = try settings(telemetry)
            defer { defaults.removePersistentDomain(forName: suite) }
            settings.select(.session)
            telemetry.clear()

            let span = telemetry.begin(operation)
            span.number(.durationMs, try #require(number(inputs["durationMs"])))
            span.fail(AnnexDiagnosticFailure.classify(NSError(
                domain: conversation, code: 1, userInfo: [NSLocalizedDescriptionKey: credential])))
            span.end()

            let snapshot = telemetry.snapshot()
            let record = try #require(snapshot.records.first)
            #expect(record.operation.rawValue == expected["operation"]?.string)
            #expect(record.measurements["durationMs"] == number(expected["durationMs"]))
            // The manual export a person shares, and the OTLP body a destination would receive.
            for data in [try telemetry.exportJSON(), try AnnexOTLPJSON.encode(snapshot.records)] {
                let exported = String(decoding: data, as: UTF8.self)
                #expect(exported.contains(operation.rawValue))
                #expect(!exported.contains(conversation) && !exported.contains(credential))
            }
            #expect(!settings.remoteEnabled && settings.destination == nil && !snapshot.remoteExportEnabled)
        }
    }

    /// Desktop's pause is host-only. Go's equivalent is turning export off after consent: nothing is sent until
    /// a separate choice turns it on again.
    @Test func nothingIsSentWithoutADestinationAndConsent() async throws {
        for (inputs, expected) in try cases("telemetryExport") {
            let telemetry = AnnexTelemetry()
            let (settings, defaults, suite) = try settings(telemetry)
            defer { defaults.removePersistentDomain(forName: suite) }
            settings.select(.session)
            if inputs["destinationEnabled"] == .bool(true) {
                try settings.configureDestination(address: "https://collector.example.invalid/v1/traces")
            }
            if inputs["consented"] == .bool(true) { settings.setRemoteEnabled(true) }
            let paused = inputs["paused"] == .bool(true)
            if paused { settings.setRemoteEnabled(false) }
            let configured = expected["configured"] == .bool(true)
            #expect(settings.remoteEnabled == configured)

            let collector = Spec22Collector()
            let exporter = AnnexOTLPExporter(transport: collector)
            func flush() async {
                await exporter.flush(configuration: settings.destination, enabled: settings.remoteEnabled,
                                     records: telemetry.snapshot().records)
            }
            await flush()
            telemetry.record(.wake)
            await flush()
            #expect(await collector.requests.count == (configured ? 1 : 0))
            #expect(!telemetry.snapshot().records.isEmpty, "Local recording does not depend on a destination")

            let restored = AnnexDiagnosticSettings(defaults: defaults, telemetry: AnnexTelemetry())
            #expect(restored.remoteEnabled == configured)
            if paused {
                settings.setRemoteEnabled(true)
                await flush()
                telemetry.record(.foreground)
                await flush()
                #expect(await collector.requests.count == 1)
            }
        }
    }

    @Test func connectionTracingCorrelatesOneConnectionWithoutEnablingExport() throws {
        for (inputs, expected) in try cases("connectionTracing") {
            let instance = try #require(inputs["serviceInstanceId"]?.string.flatMap(UUID.init(uuidString:)))
            let attempt = try #require(inputs["connectionAttemptId"]?.string.flatMap(UUID.init(uuidString:)))
            let hello = AnnexTelemetryHandshake.Request(instanceID: instance, attemptID: attempt)
            let sent = try JSONDecoder().decode(AnnexJSON.self, from: JSONEncoder().encode(hello))
            #expect(sent == inputs)

            let desktopID = "44444444-4444-4444-8444-444444444444", connectionID = "33333333-3333-4333-8333-333333333333"
            guard case .object(var reply) = expected else { throw AnnexTransportError.malformedResponse }
            reply["serviceInstanceId"] = .string(desktopID)
            reply["connectionId"] = .string(connectionID)
            let data = try JSONEncoder().encode(AnnexJSON.object(reply))
            let binding = try AnnexTelemetryHandshake.validate(data, request: hello)

            let telemetry = AnnexTelemetry(instanceID: instance)
            telemetry.setEnabled(true)
            let span = telemetry.begin(.connection)
            binding.annotate(span)
            span.end()
            let record = try #require(telemetry.snapshot().records.first)
            #expect(record.identifiers == [
                "peer.service.instance.id": desktopID,
                "annex.connection.attempt.id": attempt.uuidString.lowercased(),
                "annex.connection.id": connectionID])
            #expect(!telemetry.snapshot().remoteExportEnabled)

            // A reconnect negotiates a new attempt; the earlier connection's reply cannot be reused for it.
            let again = AnnexTelemetryHandshake.Request(instanceID: instance, attemptID: UUID())
            #expect(throws: AnnexTransportError.malformedResponse) {
                try AnnexTelemetryHandshake.validate(data, request: again)
            }
        }
    }

    @Test func aFailedPlanLimitRefreshKeepsTheLastReading() throws {
        let day = try #require(try cases("usage").first?.inputs["day"]?.string)
        let reading = CompanionHelperQuota(state: "known", weekly: .init(usedPercent: 40))
        func summary(_ quota: CompanionHelperQuota) throws -> CompanionUsageSummary {
            var value = try CompanionUsageSummary(json: .object([
                "days": .integer(7), "since": .string(day), "roles": .array([]), "otherProviders": .array([]),
                "providers": .array([.object(["id": .string("p"), "name": .string("P"), "quotaKind": .string("reader")])]),
                "noLines": .bool(false), "linesRecorded": .bool(true)]))
            value.providers[0].quota = quota
            return value
        }
        let held = try summary(reading)
        let failed = try summary(.init(state: "unknown", unknownReason: "read_failed")).retainingPlanLimits(from: held)
        #expect(failed.summary.providers[0].quota == reading && failed.retainedProviderIDs == ["p"])
        let none = try summary(.init(state: "unknown", unknownReason: "not_applicable")).retainingPlanLimits(from: held)
        #expect(none.summary.providers[0].quota?.unknownReason == "not_applicable" && none.retainedProviderIDs.isEmpty)
    }
}
