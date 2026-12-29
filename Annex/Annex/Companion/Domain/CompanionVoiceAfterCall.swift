import Foundation
import Observation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

// After-call summary and transcript (#1024). The computer's broker is the only writer: it keeps the summary and the
// transcript, and there is no audio anywhere. The phone only reads them for a call it made on the same pairing,
// keeps what it read in memory while the card is on screen, and stores nothing.
//
// Desktop contract (`src/main/services/annex-voice-routes.ts` & `src/shared/voice-broker.ts`):
//   GET /api/v1/mobile/voice/session/{id}/summary → {sessionId, status: pending|written|unavailable, summary?, endedAt?, endReason?}
//   GET /api/v1/mobile/voice/session/{id}/transcript?cursor= → {sessionId, turns: [{at, speaker, text}], nextCursor?}
//   Event: voice.summary_ready { sessionId, messageId? }
//   Unknown, foreign, expired or re-paired ids → session_gone; expired cursor → cursor_expired (re-read from start once).

nonisolated enum CompanionVoiceSummaryStatus: Equatable, Sendable {
    /// The computer is still writing it.
    case pending
    case written(String)
    /// The computer gave up writing one; the transcript may still be readable.
    case unavailable
}

nonisolated struct CompanionVoiceTranscriptTurn: Equatable, Sendable {
    let at: Date?
    let speaker: CompanionVoiceSpeaker
    let text: String
}

nonisolated struct CompanionVoiceTranscriptPage: Equatable, Sendable {
    let turns: [CompanionVoiceTranscriptTurn]
    /// Opaque; passed back unchanged. TODO(contract): bound to session, device and pairing; expires (~10 min).
    let nextCursor: String?
}

/// Reads the computer's after-call summary and transcript over the paired, authenticated connection.
protocol CompanionVoiceSummarySource: AnyObject {
    /// False until the broker contract is agreed and the computer offers it. Nothing is requested while false.
    @MainActor var isAvailable: Bool { get }
    @MainActor func summary(hostID: String, sessionID: String) async throws -> CompanionVoiceSummaryStatus
    @MainActor func transcript(hostID: String, sessionID: String, cursor: String?) async throws -> CompanionVoiceTranscriptPage
}

/// The shipped source: the summary contract isn't agreed, so there is no after-call card and no request.
@MainActor final class CompanionUnavailableVoiceSummarySource: CompanionVoiceSummarySource {
    nonisolated deinit {}
    var isAvailable: Bool { false }
    func summary(hostID: String, sessionID: String) async throws -> CompanionVoiceSummaryStatus { .unavailable }
    func transcript(hostID: String, sessionID: String, cursor: String?) async throws -> CompanionVoiceTranscriptPage {
        .init(turns: [], nextCursor: nil)
    }
}

/// The after-call card for the call that just finalized. One at a time; a new finalization replaces it.
@MainActor @Observable final class CompanionVoiceAfterCall {
    // ARC-only teardown: one fenced polling task, cancelled on replace and clear; see docs/isolated-deinit.md.
    nonisolated deinit {}

    enum Summary: Equatable {
        case loading
        case pending
        case written(String)
        case unavailable
        /// The computer no longer has this call (`session_gone`).
        case gone
    }
    struct Card: Equatable {
        let hostID: String
        let sessionID: String
        var summary: Summary
    }
    enum Transcript: Equatable {
        case notLoaded
        case loading
        case loaded([CompanionVoiceTranscriptTurn], nextCursor: String?)
        case failed
    }

    /// TODO(contract): approximate; the broker retries the summary on its side, the phone only reads it back.
    static let summaryReads = 4
    static let summaryReadInterval: Duration = .seconds(5)
    /// TODO(contract): page cap is the computer's (≈200 turns / 64 KB); the phone only bounds how much it holds.
    static let maximumTurns = 1_000

    private(set) var card: Card?
    private(set) var transcript: Transcript = .notLoaded

    private let source: any CompanionVoiceSummarySource
    private let clock: AnnexClock
    /// Incremented only when the card itself is created, replaced or cleared; fences both summary and transcript loads.
    private var cardGeneration = 0
    /// Incremented whenever a summary poll is replaced (including by `voice.summary_ready`) without fencing transcript loads.
    private var summaryGeneration = 0
    /// True only when the server explicitly returned `unavailable`, distinguishing it from polling timeout exhaustion.
    private var summaryConfirmedUnavailable = false
    private var polling: Task<Void, Never>?

    init(source: any CompanionVoiceSummarySource, clock: AnnexClock = .live) {
        self.source = source; self.clock = clock
    }

    /// Hooked to `CompanionVoiceController.onFinalized`, which fires once per call. Reads only; never resubmits,
    /// never starts a session. With the live source unavailable this does nothing.
    func callFinalized(_ record: CompanionVoiceCallRecord) {
        guard source.isAvailable, let sessionID = record.lastSessionID else { return }
        clear()
        cardGeneration += 1
        summaryGeneration += 1
        summaryConfirmedUnavailable = false
        let currentCard = cardGeneration
        let currentSummary = summaryGeneration
        card = .init(hostID: record.hostID, sessionID: sessionID, summary: .loading)
        transcript = .notLoaded
        polling = Task { [weak self] in
            await self?.readSummary(cardGeneration: currentCard, summaryGeneration: currentSummary, maxReads: Self.summaryReads)
        }
    }

    /// `voice.summary_ready` on the paired event stream: trigger an immediate summary read if this card is still waiting
    /// or timed out locally without an explicit server `unavailable`, without disturbing an in-flight transcript load.
    func summaryReady(hostID: String, sessionID: String) {
        guard source.isAvailable, let card, card.hostID == hostID, card.sessionID == sessionID else { return }
        let canWake = card.summary == .loading || card.summary == .pending
            || (card.summary == .unavailable && !summaryConfirmedUnavailable)
        guard canWake else { return }
        polling?.cancel()
        summaryGeneration += 1
        let currentCard = cardGeneration
        let currentSummary = summaryGeneration
        polling = Task { [weak self] in
            await self?.readSummary(cardGeneration: currentCard, summaryGeneration: currentSummary, maxReads: 2)
        }
    }

    /// The card was closed: forget everything read for it.
    func clear() {
        cardGeneration += 1
        summaryGeneration += 1
        summaryConfirmedUnavailable = false
        polling?.cancel(); polling = nil
        card = nil
        transcript = .notLoaded
    }

    /// A bounded number of reads while the computer is still writing; `voice.summary_ready` wakes this immediately.
    private func readSummary(cardGeneration currentCard: Int, summaryGeneration currentSummary: Int, maxReads: Int) async {
        guard let card else { return }
        for read in 0..<maxReads {
            if read > 0 {
                do { try await clock.sleep(Self.summaryReadInterval) } catch { return }
            }
            guard currentCard == cardGeneration, currentSummary == summaryGeneration else { return }
            let status: CompanionVoiceSummaryStatus
            do { status = try await source.summary(hostID: card.hostID, sessionID: card.sessionID) } catch {
                guard currentCard == cardGeneration, currentSummary == summaryGeneration else { return }
                let failure = error as? CompanionVoiceFailure
                if failure == .sessionGone || failure == .notPaired { self.card?.summary = .gone; return }
                if failure == .updateDesktop, self.card?.summary == .loading { self.clear(); return }
                continue
            }
            guard currentCard == cardGeneration, currentSummary == summaryGeneration else { return }
            switch status {
            case .written(let text):
                summaryConfirmedUnavailable = false
                self.card?.summary = .written(text)
                return
            case .unavailable:
                summaryConfirmedUnavailable = true
                self.card?.summary = .unavailable
                return
            case .pending:
                self.card?.summary = .pending
            }
        }
        guard currentCard == cardGeneration, currentSummary == summaryGeneration else { return }
        // Still not written after the bounded reads: say so (without marking explicit server refusal, so a late
        // `voice.summary_ready` can still wake and fetch it); the transcript stays readable.
        self.card?.summary = .unavailable
    }

    /// View transcript, then each "Show more". On `cursor_expired`, re-read from the start once.
    func loadTranscript() async {
        guard let card, card.summary != .gone else { return }
        let cursor: String?
        let existing: [CompanionVoiceTranscriptTurn]
        switch transcript {
        case .loading: return
        case .loaded(let turns, let next):
            guard let next else { return }
            cursor = next; existing = turns
        case .notLoaded, .failed:
            cursor = nil; existing = []
        }
        let currentCard = cardGeneration
        transcript = .loading
        do {
            let page = try await source.transcript(hostID: card.hostID, sessionID: card.sessionID, cursor: cursor)
            guard currentCard == cardGeneration else { return }
            let turns = Array((existing + page.turns).prefix(Self.maximumTurns))
            transcript = .loaded(turns, nextCursor: turns.count < Self.maximumTurns ? page.nextCursor : nil)
        } catch {
            guard currentCard == cardGeneration else { return }
            let failure = error as? CompanionVoiceFailure
            if failure == .cursorExpired, cursor != nil {
                do {
                    let fresh = try await source.transcript(hostID: card.hostID, sessionID: card.sessionID, cursor: nil)
                    guard currentCard == cardGeneration else { return }
                    let turns = Array(fresh.turns.prefix(Self.maximumTurns))
                    transcript = .loaded(turns, nextCursor: turns.count < Self.maximumTurns ? fresh.nextCursor : nil)
                    return
                } catch {
                    guard currentCard == cardGeneration else { return }
                    let retryFailure = error as? CompanionVoiceFailure
                    if retryFailure == .sessionGone || retryFailure == .notPaired { self.card?.summary = .gone }
                    transcript = .failed
                    return
                }
            }
            if failure == .sessionGone || failure == .notPaired { self.card?.summary = .gone }
            transcript = existing.isEmpty ? .failed : .loaded(existing, nextCursor: cursor)
        }
    }
}
