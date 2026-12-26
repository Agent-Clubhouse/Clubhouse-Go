import AnnexTestSupport
import Foundation
import Observation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@Suite @MainActor struct CompanionVoiceLifecycleMutationEfficacyTests {
    // MARK: Catalog lifetime and pairing

    @MainActor private final class Catalog {
        nonisolated deinit {}
        var pairing: CompanionVoicePairingBinding? = .init(hostID: "mac", incarnation: UUID(), epoch: UUID())
        var response = AnnexHTTPResponse(status: 200, data: Data("""
            {"availability":{"voice":{"enabled":true,"disclosureVersion":2},"group":{"version":1,"enabled":true}}}
            """.utf8))
        var requests: [CompanionVoicePairingBinding] = []
        var logs: [String] = []

        func availability() -> CompanionVoiceAvailability {
            CompanionVoiceAvailability(binding: { _ in self.pairing }, fetch: { binding in
                self.requests.append(binding)
                return self.response
            }, clock: AnnexManualClock().clock, log: { self.logs.append($0) })
        }
    }

    @Test func buttonAndRefusalFollowTheCurrentPairingAndLocalSetting() async {
        let catalog = Catalog()
        let availability = catalog.availability()
        await availability.screenOpened(hostID: "mac", enabledLocally: true)?.value
        #expect(availability.showsCallButton(hostID: "mac", enabledLocally: true))
        #expect(availability.callSubtitle(hostID: "mac") == nil)

        catalog.response = .init(status: 200, data: Data("""
            {"availability":{"voice":{"enabled":false,"disclosureVersion":2,"reasons":["provider_unsupported_for_paired_calls"]}}}
            """.utf8))
        await availability.screenOpened(hostID: "mac", enabledLocally: true)?.value
        #expect(availability.callSubtitle(hostID: "mac") != nil)
        #expect(!availability.showsCallButton(hostID: "mac", enabledLocally: false))

        catalog.pairing = .init(hostID: "mac", incarnation: UUID(), epoch: UUID())
        #expect(availability.callSubtitle(hostID: "mac") == nil)
        #expect(!availability.showsCallButton(hostID: "mac", enabledLocally: true))
        await availability.refresh(hostID: "mac", enabledLocally: true)?.value
        #expect(availability.callSubtitle(hostID: "mac") != nil)
    }

    @Test func pairingNotificationDropsBothGroupCapabilityAndOutstandingRefresh() async {
        let catalog = Catalog()
        let availability = catalog.availability()
        await availability.screenOpened(hostID: "mac", enabledLocally: true)?.value
        #expect(availability.groupCapability(hostID: "mac")?.enabled == true)

        let refresh = availability.screenOpened(hostID: "mac", enabledLocally: true)
        availability.pairingChanged(hostID: "mac")
        #expect(availability.groupCapability(hostID: "mac") == nil)
        await refresh?.value
        #expect(!availability.showsCall(hostID: "mac", enabledLocally: true))
        #expect(availability.groupCapability(hostID: "mac") == nil)
    }

    @Test func missingBindingInvalidatesBothTheCachedAnswerAndThePendingOne() async {
        let catalog = Catalog()
        let availability = catalog.availability()
        let pairing = catalog.pairing
        await availability.screenOpened(hostID: "mac", enabledLocally: true)?.value
        #expect(availability.showsCall(hostID: "mac", enabledLocally: true))
        let refresh = availability.screenOpened(hostID: "mac", enabledLocally: true)
        catalog.pairing = nil
        #expect(availability.refresh(hostID: "mac", enabledLocally: true) == nil)
        catalog.pairing = pairing
        #expect(!availability.showsCall(hostID: "mac", enabledLocally: true))
        await refresh?.value
        #expect(!availability.showsCall(hostID: "mac", enabledLocally: true))
    }

    @Test func firstScreenDuringSuspensionDefersItsProbeUntilForeground() async {
        let catalog = Catalog()
        let availability = catalog.availability()
        availability.suspended()
        #expect(availability.screenOpened(hostID: "mac", enabledLocally: true) == nil)
        #expect(catalog.requests.isEmpty)
        for task in availability.foregrounded(enabledLocally: true) { await task.value }
        #expect(catalog.requests.map(\.hostID) == ["mac"])
        #expect(availability.showsCall(hostID: "mac", enabledLocally: true))
    }

    @Test func concurrentRefreshesShareATaskOnlyWithinOnePairing() async throws {
        let catalog = Catalog()
        let availability = catalog.availability()
        let first = try #require(availability.refresh(hostID: "mac", enabledLocally: true))
        let joined = availability.refresh(hostID: "mac", enabledLocally: true)
        #expect(joined == first)
        let replacement = CompanionVoicePairingBinding(hostID: "mac", incarnation: UUID(), epoch: UUID())
        catalog.pairing = replacement
        let next = availability.refresh(hostID: "mac", enabledLocally: true)
        await first.value
        await next?.value
        #expect(catalog.requests.count == 2)
        #expect(catalog.requests.contains(replacement))
        #expect(availability.showsCall(hostID: "mac", enabledLocally: true))
    }

    @Test func refusalThatArrivesAfterRePairingIsNotLoggedOrCached() async {
        let catalog = Catalog()
        let availability = catalog.availability()
        let previous = catalog.pairing
        catalog.response = .init(status: 403, data: Data())
        let pending = availability.screenOpened(hostID: "mac", enabledLocally: true)
        catalog.pairing = .init(hostID: "mac", incarnation: UUID(), epoch: UUID())
        await pending?.value
        #expect(catalog.logs.isEmpty)
        catalog.pairing = previous
        let retry = availability.refresh(hostID: "mac", enabledLocally: true)
        #expect(retry != nil)
        await retry?.value
        #expect(catalog.logs.count == 1)
    }

    @Test func olderAnswerCannotDisplaceAStillPendingForcedProbe() async {
        let catalog = Catalog()
        let replies = AsyncStream<CheckedContinuation<AnnexHTTPResponse, Never>>.makeStream()
        var requests = replies.stream.makeAsyncIterator()
        let availability = CompanionVoiceAvailability(binding: { _ in catalog.pairing }, fetch: { _ in
            await withCheckedContinuation { replies.continuation.yield($0) }
        }, log: { catalog.logs.append($0) })
        let older = availability.screenOpened(hostID: "mac", enabledLocally: true)
        let first = await requests.next()
        let newer = availability.screenOpened(hostID: "mac", enabledLocally: true)
        let second = await requests.next()
        first?.resume(returning: .init(status: 500, data: Data()))
        await older?.value
        #expect(catalog.logs.isEmpty)
        second?.resume(returning: catalog.response)
        await newer?.value
        #expect(availability.showsCall(hostID: "mac", enabledLocally: true))
    }

    // MARK: After-call summary and transcript

    private func record(_ session: String) -> CompanionVoiceCallRecord {
        .init(hostID: "mac", sessionIDs: [session], outcome: .ended(.hangup))
    }

    private func nextCardChange(_ after: CompanionVoiceAfterCall) async {
        await withCheckedContinuation { (changed: CheckedContinuation<Void, Never>) in
            withObservationTracking { _ = after.card } onChange: { changed.resume() }
        }
    }

    @Test func fourthSummaryReadCanRecoverAfterThreeTransientFailures() async {
        let source = CompanionMockVoiceSummarySource()
        source.summaryResults = [.fail(.network), .fail(.network), .fail(.network), .status(.written("Recovered"))]
        // Advance at each requested delay. Only the terminal result should change the card.
        let time = AnnexManualClock(origin: .init(timeIntervalSince1970: 0))
        let start = time.now
        let clock = AnnexClock(now: time.clock.now, sleep: { @concurrent delay in
            #expect(delay == .seconds(5))
            time.advance(by: delay)
        }, monotonicNow: time.clock.monotonicNow)
        let after = CompanionVoiceAfterCall(source: source, clock: clock)
        after.callFinalized(record("last"))
        #expect(after.card == .init(hostID: "mac", sessionID: "last", summary: .loading))
        await nextCardChange(after)
        #expect(source.summaryReads == ["last", "last", "last", "last"])
        #expect(time.now.timeIntervalSince(start) == 15)
        #expect(after.card?.summary == .written("Recovered"))
    }

    @Test func immediateReplacementStartsOnlyOneReadAndClosingCancelsItsRetry() async {
        let source = CompanionMockVoiceSummarySource.scenario()
        source.summaryResults = [.status(.pending)]
        let time = AnnexManualClock()
        let after = CompanionVoiceAfterCall(source: source, clock: time.clock)
        after.callFinalized(record("old"))
        after.callFinalized(record("new"))
        await time.waitForSleepers()
        #expect(source.summaryReads == ["new"])
        await after.loadTranscript()
        guard case .loaded(let turns, _) = after.transcript else {
            Issue.record("Expected a transcript before closing the card")
            after.clear()
            return
        }
        #expect(!turns.isEmpty)
        after.clear()
        #expect(time.sleeperCount == 0)
        #expect(after.card == nil)
        #expect(after.transcript == .notLoaded)
    }

    // Run a transition inside a read, before its result reaches the card.
    @MainActor private final class ReadSource: CompanionVoiceSummarySource {
        nonisolated deinit {}
        let isAvailable = true
        var readSummary: @MainActor (String) throws -> CompanionVoiceSummaryStatus = { _ in .unavailable }
        var duringFirstPage: (@MainActor () async throws -> Void)?
        var pageReads: [String] = []

        func summary(hostID: String, sessionID: String) async throws -> CompanionVoiceSummaryStatus {
            #expect(hostID == "mac")
            return try readSummary(sessionID)
        }

        func transcript(hostID: String, sessionID: String, cursor: String?) async throws -> CompanionVoiceTranscriptPage {
            #expect(hostID == "mac")
            pageReads.append(sessionID)
            if pageReads.count == 1 { try await duringFirstPage?() }
            return .init(turns: [.init(at: nil, speaker: .person, text: "Old call")], nextCursor: nil)
        }
    }

    @Test(arguments: [false, true])
    func oldSummaryCannotWriteTextOrGoneOntoReplacement(sessionGone: Bool) async {
        let source = ReadSource()
        let after = CompanionVoiceAfterCall(source: source)
        let replacement = record("new")
        let started = AsyncStream<Void>.makeStream()
        source.readSummary = { [weak after] session in
            if session == "old" {
                after?.callFinalized(replacement)
                if sessionGone { throw CompanionVoiceFailure.sessionGone }
                return .written("Old text")
            }
            #expect(after?.card == .init(hostID: "mac", sessionID: "new", summary: .loading))
            started.continuation.yield(())
            return .written("New text")
        }
        after.callFinalized(record("old"))
        var events = started.stream.makeAsyncIterator()
        _ = await events.next()
        #expect(after.card?.summary == .written("New text"))
    }

    @Test(arguments: [false, true])
    func inFlightPageIgnoresDuplicateLoadAndCannotReviveClosedCard(replace: Bool) async {
        let source = ReadSource()
        let after = CompanionVoiceAfterCall(source: source)
        let replacement = record("new")
        source.duringFirstPage = { [weak after] in
            #expect(after?.transcript == .loading)
            await after?.loadTranscript()
            if replace {
                after?.callFinalized(replacement)
                throw CompanionVoiceFailure.sessionGone
            }
            after?.clear()
        }
        after.callFinalized(record("old"))
        await after.loadTranscript()
        #expect(source.pageReads == ["old"])
        #expect(after.transcript == .notLoaded)
        if replace {
            #expect(after.card?.sessionID == "new")
            #expect(after.card?.summary != .gone)
        } else {
            #expect(after.card == nil)
        }
    }

    @Test func firstPageCanRetryNetworkFailureButSessionGoneStopsFurtherReads() async {
        let source = CompanionMockVoiceSummarySource()
        source.summaryResults = [.status(.written("Complete"))]
        let after = CompanionVoiceAfterCall(source: source)
        after.callFinalized(record("last"))
        await nextCardChange(after)
        source.transcriptFailure = .network
        await after.loadTranscript()
        #expect(after.transcript == .failed)
        source.transcriptFailure = .sessionGone
        await after.loadTranscript()
        #expect(after.card?.summary == .gone)
        await after.loadTranscript()
        #expect(source.transcriptReads == [nil, nil])
    }

    @Test func transcriptKeepsTheFirstThousandTurnsInOrderAndDropsItsCursor() async {
        let source = CompanionMockVoiceSummarySource()
        source.summaryResults = [.status(.unavailable)]
        let turns = (0...1000).map { CompanionVoiceTranscriptTurn(at: nil, speaker: .person, text: "Turn \($0)") }
        source.pages[nil] = .init(turns: Array(turns.prefix(900)), nextCursor: "more")
        source.pages["more"] = .init(turns: Array(turns.dropFirst(900)), nextCursor: "excess")
        let after = CompanionVoiceAfterCall(source: source)
        after.callFinalized(record("last"))
        await after.loadTranscript()
        await after.loadTranscript()
        guard case .loaded(let loaded, let cursor) = after.transcript else {
            Issue.record("Expected the combined transcript")
            return
        }
        #expect(loaded.count == 1000)
        #expect(loaded.elementsEqual(turns.prefix(1000)))
        #expect(cursor == nil)
        await after.loadTranscript()
        #expect(source.transcriptReads == [nil, "more"])
    }

    // MARK: In-memory system-call diagnostics

    @Test func stageChangesUpdateTheOriginalAttemptWithoutReorderingOrDuplicatingIt() {
        var earlier = CompanionSystemCallReceipt()
        #expect(CompanionSystemCallReceiptLog.last == earlier.summary)
        earlier.reached(.requested)
        let later = CompanionSystemCallReceipt()
        earlier.reached(.accepted)
        earlier.reached(.requested)
        #expect(earlier.summary.stages == [.requested, .accepted])
        #expect(CompanionSystemCallReceiptLog.entries.suffix(2) == [earlier.summary, later.summary])

        earlier.fellBack(.prepareCategoryFailed, error: NSError(domain: "AVFoundationErrorDomain", code: -42))
        let finished = earlier.summary
        #expect(finished.fields == [
            "attempt=\(finished.attempt)", "stage=requested", "stage=accepted",
            "fallback=prepareCategoryFailed", "error=audioSession", "code=-42",
        ])
        earlier.reached(.audioPrepared)
        #expect(earlier.summary == finished)
        #expect(CompanionSystemCallReceiptLog.entries.suffix(2) == [finished, later.summary])
    }

    @Test func lateSuccessCannotReinsertAFinishedAttemptAfterEightNewerStarts() {
        var evicted = CompanionSystemCallReceipt()
        evicted.fellBack(.cancelled)
        let recent = (0..<8).map { _ in CompanionSystemCallReceipt().summary }
        #expect(CompanionSystemCallReceiptLog.entries == recent)
        evicted.succeeded()
        #expect(CompanionSystemCallReceiptLog.entries == recent)
    }

    @Test func diagnosticReadoutDistinguishesMissingRegistrationFromAnInterruptedStart() {
        var summary = CompanionSystemCallReceipt.Summary(
            attempt: 7, stages: [.requested, .accepted], fallback: .timeout, elapsedMs: 84.75, isFinished: true)
        #expect(summary.readout == "Start 7: timed out · reached accepted · 85 ms")
        summary.fallback = .cancelled
        #expect(summary.readout == "Start 7: ended before connecting · reached accepted · 85 ms")
        summary.stages.append(.connected)
        summary.fallback = .notRegistered
        #expect(summary.readout == "Start 7: connected, not in the system call list · 85 ms")
    }
}
